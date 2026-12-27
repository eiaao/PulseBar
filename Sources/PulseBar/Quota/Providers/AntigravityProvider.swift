import Foundation

/// Antigravity：只调用官方 CLI `agy usage --json`，不直接读私有接口（Google 条款限制）。
struct AntigravityProvider: QuotaProvider {
    static let candidates = ["~/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]

    let descriptor = ProviderDescriptor(
        id: "antigravity",
        name: "Antigravity",
        brandID: "antigravity",
        kind: .subscription,
        category: .codingTool,
        summary: LocalizedMessage("provider.antigravity.summary"),
        access: .localCredential(disclosures: { _ in [
            AccessDisclosure(kind: .command, title: LocalizedMessage("provider.antigravity.command.title"),
                             detail: LocalizedMessage("provider.antigravity.command.detail")),
        ] }),
        regions: [],
        options: [],
        toolCandidates: AntigravityProvider.candidates,
        keywords: ["Google", "Gemini", "agy"]
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        guard let tool = CLIRunner.findTool(custom: context.source.toolPath, candidates: Self.candidates) else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.antigravity.notFound"))
        }
        // 输出里没有账号，只有日志里有。让它写到单独的文件，读到的就一定是这次查询的账号。
        let log = QuotaPaths.probeDirectory.appendingPathComponent("agy-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        var result = try await run(tool, ["--log-file", log.path, "usage", "--json"])
        if result.exitCode != 0, result.stderrText.contains("flags provided but not defined") {
            result = try await run(tool, ["usage", "--json"]) // 旧版 agy 没有 --log-file：只是不显示账号
        }
        guard result.exitCode == 0 else {
            let message = (result.stderrText + result.stdoutText).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ProviderError.toolFailed(LocalizedMessage("provider.antigravity.exitCode", ["code": Int(result.exitCode), "output": String(message.prefix(200))]))
        }
        var snapshot = try parse(result.stdoutText, now: Date())
        snapshot.account = (try? String(contentsOf: log, encoding: .utf8)).flatMap(Self.account) // 读不到就不显示，不影响额度
        snapshot.accountKey = context.accountKey(snapshot.account?.lowercased())
        return snapshot
    }

    private func run(_ tool: String, _ arguments: [String]) async throws -> CLIResult {
        try await CLIRunner.run(tool, arguments, workingDirectory: QuotaPaths.probeDirectory,
                                environment: ["AGY_CLI_DISABLE_AUTO_UPDATE": "true"], timeout: 25)
    }

    /// 日志里的登录邮箱。这不是官方承诺的格式，以后可能变。
    static func account(inLog text: String) -> String? {
        text.matches(of: #/OAuth: authenticated successfully as (\S+@\S+)/#).last.map { String($0.1) }
    }

    struct Output: Decodable {
        struct Command: Decodable { struct DataBlock: Decodable { let groups: [Group]? }; let data: DataBlock? }
        struct Group: Decodable { let buckets: [Bucket]? }
        struct Bucket: Decodable {
            let bucketId: String?
            let id: String?
            let remainingFraction: Double?
            let remaining_fraction: Double?
            let resetTime: String?
            let reset_time: String?
            let disabled: Bool?
        }
        let status: String?
        let error: String?
        let command: Command?
        let groups: [Group]?
    }

    /// 输出前面可能夹杂提示文字，取最后一行 JSON。
    func parse(_ text: String, now: Date) throws -> ProviderSnapshot {
        guard let line = text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) })
            .last(where: { $0.hasPrefix("{") }) else {
            throw ProviderError.responseChanged(LocalizedMessage("provider.antigravity.noJSON"))
        }
        let output = try QuotaJSON.decode(Output.self, from: Data(line.utf8), what: LocalizedMessage("provider.payload.output", ["command": "agy usage"]))
        if output.status?.uppercased() == "ERROR" {
            if let message = output.error, message.range(of: "sign in|signed in|login|unauthenticated|expired", options: [.regularExpression, .caseInsensitive]) != nil {
                throw ProviderError.authExpired(LocalizedMessage("provider.antigravity.signedOut"))
            }
            throw ProviderError.toolFailed(output.error.map(LocalizedMessage.verbatim) ?? LocalizedMessage("provider.antigravity.unknownError"))
        }
        let groups = output.command?.data?.groups ?? output.groups ?? []
        var byID: [String: Output.Bucket] = [:]
        for bucket in groups.flatMap({ $0.buckets ?? [] }) where bucket.disabled != true {
            guard let id = bucket.bucketId ?? bucket.id, byID[id] == nil else { continue }
            byID[id] = bucket
        }
        let specs: [(String, LocalizedMessage, TimeInterval)] = [
            ("gemini-5h", LocalizedMessage("window.scoped.fiveHour", ["name": "Gemini"]), 5 * 3600),
            ("gemini-weekly", LocalizedMessage("window.scoped.weekly", ["name": "Gemini"]), 7 * 86400),
            ("3p-5h", LocalizedMessage("window.pool.fiveHour", ["name": "Claude"]), 5 * 3600),
            ("3p-weekly", LocalizedMessage("window.pool.weekly", ["name": "Claude"]), 7 * 86400),
            ("gemini-argon-wtu-weekly", LocalizedMessage("window.scoped.weekly", ["name": "Argon"]), 7 * 86400),
        ]
        var snapshot = ProviderSnapshot(fetchedAt: now)
        for (id, label, duration) in specs {
            // 没有剩余比例的桶直接丢掉，不当作 0%。
            guard let bucket = byID[id], let fraction = bucket.remainingFraction ?? bucket.remaining_fraction else { continue }
            snapshot.windows.append(QuotaWindow(
                id: id, label: label, usedPercent: (1 - fraction) * 100,
                resetsAt: QuotaDates.iso(bucket.resetTime ?? bucket.reset_time).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil },
                duration: duration))
        }
        if snapshot.windows.isEmpty {
            throw ProviderError.responseChanged(LocalizedMessage("provider.antigravity.noKnownQuota"))
        }
        return snapshot
    }
}
