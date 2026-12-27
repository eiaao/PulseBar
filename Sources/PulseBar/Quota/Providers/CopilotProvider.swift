import Foundation

/// GitHub Copilot：启动用户装的 Copilot CLI，用官方 SDK 的本机协议问一次账户额度就退出。不建会话，不发提问，登录由 CLI 自己管。
/// 文档：https://github.com/microsoft/copilot-sdk/blob/main/docs/features/usage-and-billing.md 的 “Account quota and premium interactions”。接口标着实验性。
struct CopilotProvider: QuotaProvider {
    /// 官方安装脚本、Homebrew 和 `npm install -g` 的常见位置。
    static let candidates = ["~/.local/bin/copilot", "/opt/homebrew/bin/copilot", "/usr/local/bin/copilot", "~/.npm-global/bin/copilot"]
    /// 从这个版本起才返回 `meters`（最早是预发布的 1.0.130-4；1.0.129 没有）。
    static let minimumVersion = "1.0.130"

    let descriptor = ProviderDescriptor(
        id: "copilot",
        name: "GitHub Copilot",
        brandID: "copilot",
        kind: .subscription,
        category: .codingTool,
        summary: LocalizedMessage("provider.copilot.summary"),
        access: .localCredential(disclosures: { _ in [
            AccessDisclosure(kind: .command, title: LocalizedMessage("provider.copilot.command.title"), detail: LocalizedMessage("provider.copilot.command.detail")),
        ] }),
        regions: [],
        options: [],
        toolCandidates: CopilotProvider.candidates,
        keywords: [],
        // 每次都要启动一个程序，额度又多是按月算的，不用跟着全局的间隔。
        suggestedRefreshMinutes: 10
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        guard let tool = CLIRunner.findTool(custom: context.source.toolPath, candidates: Self.candidates + CLIRunner.nvmCandidates("copilot")) else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.copilot.notFound"))
        }
        // 每次运行都会写一个日志文件，关掉日志也会留下空文件：写到临时目录，用完删掉。
        let logs = FileManager.default.temporaryDirectory.appending(path: "pulsebar-copilot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logs) }
        let result = try await CLIRunner.run(
            Self.executable(tool), ["--headless", "--no-auto-update", "--log-level", "none", "--log-dir", logs.path, "--stdio"],
            workingDirectory: QuotaPaths.probeDirectory, timeout: 30, dialogue: Self.dialogue
        )
        guard Self.reply(to: Self.quotaID, in: result.stdout) != nil else { throw failure(stopped: result) }
        var (snapshot, account) = try parse(result.stdout, now: Date())
        snapshot.accountKey = context.accountKey(account)
        return snapshot
    }

    /// npm 装的是一个 node 脚本，从 Finder 启动的应用往往找不到 node。脚本只是转去运行同时装好的平台包，这里直接运行它。
    static func executable(_ tool: String) -> String {
        #if arch(arm64)
        let platform = "copilot-darwin-arm64"
        #else
        let platform = "copilot-darwin-x64"
        #endif
        let package = URL(filePath: tool).resolvingSymlinksInPath().deletingLastPathComponent()
        let programs = ["node_modules/@github/\(platform)/copilot", "../\(platform)/copilot"].map { package.appending(path: $0).standardizedFileURL.path }
        return programs.first { FileManager.default.isExecutableFile(atPath: $0) } ?? tool
    }

    // MARK: - 对话

    private static let quotaID = 2, accountID = 3

    /// 握手、问额度，再问登录的是谁。旧版回答“是谁”时可能带着 gh 的令牌，所以先看到额度里有 `meters`（新版才有）再问。
    static let dialogue = CLIDialogue(
        requests: [
            request(1, "connect") + request(quotaID, "account.getQuota", #"{"cachePolicy":"refresh"}"#),
            request(accountID, "account.getCurrentAuth"),
        ],
        progress: { index, output in
            guard let reply = reply(to: index == 0 ? quotaID : accountID, in: output) else { return .waiting }
            // 没有额度可看时不必再问；第二条的回答里也没有 `meters`，到这里就结束。
            return (try? JSONDecoder().decode(QuotaReply.self, from: reply))?.result?.meters?.isEmpty == false ? .next : .finished
        }
    )

    /// 每条消息是 `Content-Length: 字节数`、空行、JSON。
    private static func request(_ id: Int, _ method: String, _ params: String = "{}") -> Data {
        let body = #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"#
        return Data("Content-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
    }

    /// 找出对某个请求的回答；还没收全时为 nil。中间会夹着通知，CLI 也可能反过来发请求，编号和我们的重复，但带着 `method`。
    static func reply(to id: Int, in output: Data) -> Data? {
        struct Envelope: Decodable { let id: Int?; let method: String? }
        var rest = output[...]
        while let end = rest.range(of: Data("\r\n\r\n".utf8)) {
            let header = String(decoding: rest[..<end.lowerBound], as: UTF8.self)
            guard let length = header.split(whereSeparator: \.isNewline).lazy.filter({ $0.lowercased().hasPrefix("content-length:") }).compactMap({ Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) }).first,
                  rest.distance(from: end.upperBound, to: rest.endIndex) >= length else { return nil }
            let body = rest[end.upperBound..<(end.upperBound + length)]
            if let message = try? JSONDecoder().decode(Envelope.self, from: body), message.id == id, message.method == nil { return Data(body) }
            rest = rest[(end.upperBound + length)...]
        }
        return nil
    }

    // MARK: - 解析

    struct QuotaReply: Decodable {
        struct Failure: Decodable { let code: Int; let message: String }
        struct Meter: Decodable {
            let id: String
            /// 不知道或不限量时是 null。
            let percentRemaining: Double?
            let unlimited: Bool
            let resetsAt: String?
            /// ISO 8601 时长：`PT5H`、`P1W`、`P1M`。
            let windowDuration: String?
        }
        struct Details: Decodable {
            struct Snapshot: Decodable {
                let entitlementRequests, usedRequests, overage: Double
                /// 按 AI Credits 计费，不是按次数。
                let tokenBasedBilling: Bool?
            }
            /// `provider` 是 `copilot` 时才有。
            let snapshots: [String: Snapshot]?
        }
        struct Quota: Decodable {
            /// 旧版 CLI 没有这一项。
            let meters: [Meter]?
            let details: Details?
        }
        let result: Quota?
        let error: Failure?
    }

    private struct AccountReply: Decodable {
        struct Auth: Decodable {
            struct Identity: Decodable { let host: String; let login: String? }
            let authInfo: Identity?
        }
        let result: Auth?
    }

    /// 第二项是账号：GitHub 网址 / 用户名。
    func parse(_ output: Data, now: Date) throws -> (ProviderSnapshot, account: String?) {
        let what = LocalizedMessage("provider.payload.quota", ["provider": "GitHub Copilot"])
        let reply = try QuotaJSON.decode(QuotaReply.self, from: Self.reply(to: Self.quotaID, in: output) ?? Data(), what: what)
        if let error = reply.error { throw failure(error) }
        guard let meters = reply.result?.meters else { throw Self.outdated }
        // 官方写明：空的表示不知道，不是用完了。
        if meters.isEmpty { throw ProviderError.vendor(LocalizedMessage("provider.copilot.noReading")) }

        let details = reply.result?.details?.snapshots ?? [:]
        var snapshot = ProviderSnapshot(fetchedAt: now)
        for meter in meters {
            let detail = details[meter.id], name = Self.name(meter.id, usesCredits: detail?.tokenBasedBilling == true)
            let resetsAt = QuotaDates.iso(meter.resetsAt), duration = Self.seconds(meter.windowDuration, endingAt: resetsAt)
            let label = WindowNaming.label(forDuration: duration, name: name)
            guard !meter.unlimited, let remaining = meter.percentRemaining else {
                snapshot.balances.append(Balance(label: label, value: LocalizedMessage(meter.unlimited ? "provider.codex.creditsUnlimited" : "provider.copilot.unknown"), detail: nil))
                continue
            }
            snapshot.windows.append(QuotaWindow(id: [meter.id, meter.windowDuration].compactMap { $0 }.joined(separator: "-"), label: label,
                                                usedPercent: 100 - remaining, resetsAt: resetsAt, duration: duration))
            let used = LocalizedMessage("provider.copilot.used", ["name": name])
            if let detail, detail.entitlementRequests > 0, !snapshot.balances.contains(where: { $0.label == used }) {
                snapshot.balances.append(Balance(
                    label: used, value: .verbatim("\(Self.amount(detail.usedRequests)) / \(Self.amount(detail.entitlementRequests))"),
                    detail: detail.overage > 0 ? LocalizedMessage("provider.copilot.overage", ["amount": Self.amount(detail.overage)]) : nil
                ))
            }
        }
        let identity = try Self.reply(to: Self.accountID, in: output).map { try QuotaJSON.decode(AccountReply.self, from: $0, what: what) }?.result?.authInfo
        return (snapshot, identity?.login.map { "\(identity!.host)/\($0)".lowercased() })
    }

    private static func name(_ id: String, usesCredits: Bool) -> LocalizedMessage {
        switch id {
        case "premium_interactions": usesCredits ? .verbatim("AI Credits") : LocalizedMessage("provider.copilot.premium")
        case "chat": LocalizedMessage("provider.copilot.chat")
        case "completions": LocalizedMessage("provider.copilot.completions")
        default: .verbatim(id)
        }
    }

    private static func amount(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US")))
    }

    /// 月的长度不固定，从重置时间往前推；没有重置时间时按 30 天。
    static func seconds(_ duration: String?, endingAt end: Date?) -> TimeInterval? {
        guard let match = duration?.wholeMatch(of: #/P(?:(\d+)M)?(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?)?/#) else { return nil }
        func number(_ text: Substring?) -> Double { text.flatMap { Double($0) } ?? 0 }
        let months = number(match.1)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let monthly = end.map { $0.timeIntervalSince(utc.date(byAdding: .month, value: -Int(months), to: $0)!) } ?? months * 30 * 86400
        return monthly + number(match.2) * 7 * 86400 + number(match.3) * 86400 + number(match.4) * 3600 + number(match.5) * 60
    }

    // MARK: - 出错

    private static let outdated = ProviderError.notConfigured(LocalizedMessage("provider.copilot.outdated", ["version": minimumVersion]))

    private func failure(_ error: QuotaReply.Failure) -> ProviderError {
        if error.code == -32601 { return Self.outdated } // 没有这个方法
        if error.message.localizedCaseInsensitiveContains("not authenticated") { return .authExpired(LocalizedMessage("provider.copilot.signedOut")) }
        return .toolFailed(LocalizedMessage("error.vendorReply", ["provider": "Copilot CLI", "reason": error.message]))
    }

    /// 没回答就退出了。不认识启动参数的是太旧，或者是另一个也叫 copilot 的程序；旧的 npm 包没有平台包，又找不到 node。
    func failure(stopped result: CLIResult) -> ProviderError {
        if (result.stderrText + result.stdoutText).range(of: "unknown (option|flag|argument|command)|unexpected argument|env: node", options: [.regularExpression, .caseInsensitive]) != nil { return Self.outdated }
        // 标准输出是协议正文，里面可能有用户名，不能写进错误。
        let reason = String(result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        return .toolFailed(LocalizedMessage("error.vendorReply", ["provider": "Copilot CLI", "reason": reason.isEmpty ? "exit \(result.exitCode)" : reason]))
    }
}
