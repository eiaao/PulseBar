import Foundation

/// Qoder：启动用户装的 `qodercli`，照官方 SDK 的 `getUsageInfo()` 用本机协议问一次额度就退出。不保存会话，不发提问，登录由它自己管。
/// 文档：https://docs.qoder.com/cli/sdk/cost-usage.md ；消息格式见 npm 包 @qoder-ai/qoder-agent-sdk 的 dist/protocol
struct QoderProvider: QuotaProvider {
    /// 官方安装脚本和 `npm install -g` 的常见位置。
    static let candidates = ["~/.local/bin/qodercli", "/opt/homebrew/bin/qodercli", "/usr/local/bin/qodercli", "~/.npm-global/bin/qodercli"]

    let descriptor = ProviderDescriptor(
        id: "qoder",
        name: "Qoder",
        brandID: "qoder",
        kind: .subscription,
        category: .codingTool,
        summary: LocalizedMessage("provider.qoder.summary"),
        access: .localCredential(disclosures: { _ in [
            AccessDisclosure(kind: .command, title: LocalizedMessage("provider.cli.title", ["command": "qodercli --print --input-format stream-json"]), detail: LocalizedMessage("provider.qoder.detail")),
        ] }),
        regions: [],
        options: [],
        toolCandidates: QoderProvider.candidates,
        keywords: ["qodercli"],
        suggestedRefreshMinutes: 10,
        needsExpiry: { $0.id == "plan" }
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        guard let tool = CLIRunner.findTool(custom: context.source.toolPath, candidates: Self.candidates + CLIRunner.nvmCandidates("qodercli")) else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.cli.notFound", ["tool": "qodercli", "install": "npm install -g @qoder-ai/qodercli", "login": Self.login]))
        }
        // 它每次启动都往全局的 Git 忽略文件（`$XDG_CONFIG_HOME/git/ignore`，默认在 `~/.config`）里加规则：让它写到临时目录，用完删掉。登录不在那里。
        let config = FileManager.default.temporaryDirectory.appending(path: "pulsebar-qoder-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: config) }
        let result = try await CLIRunner.run(tool, ["--print", "--output-format", "stream-json", "--input-format", "stream-json", "--no-session-persistence"],
                                             workingDirectory: QuotaPaths.probeDirectory, environment: ["XDG_CONFIG_HOME": config.path], timeout: 30, dialogue: Self.dialogue)
        guard let reply = Self.reply(to: Self.usageID, in: result.stdout) else { throw failure(stopped: result) }
        var (snapshot, user) = try parse(reply, now: Date())
        snapshot.accountKey = context.accountKey(user)
        return snapshot
    }

    private static let login = "qodercli login", usageID = "2"

    static let dialogue = CLIDialogue(
        requests: [
            Data((#"{"type":"control_request","request_id":"1","request":{"type":"initialize","subtype":"initialize"}}"# + "\n").utf8),
            Data((#"{"type":"control_request","request_id":"2","request":{"type":"get_usage_info","subtype":"get_usage_info"}}"# + "\n").utf8),
        ],
        progress: { index, output in reply(to: "\(index + 1)", in: output) == nil ? .waiting : .next }
    )

    static func reply(to id: String, in output: Data) -> Data? {
        struct Envelope: Decodable {
            /// 只有回答才有这一层，它反过来发的请求没有。
            struct Response: Decodable { let request_id: String }
            let response: Response
        }
        return output.firstLine { (message: Envelope) in message.response.request_id == id }
    }

    /// 没登录时它一启动就退出，原因在 stderr。
    func failure(stopped result: CLIResult) -> ProviderError {
        if result.stderrText.localizedCaseInsensitiveContains("not logged in") {
            return .authExpired(LocalizedMessage("provider.cli.signedOut", ["provider": "qodercli", "command": Self.login]))
        }
        return .toolFailed(LocalizedMessage("error.vendorReply", ["provider": "qodercli", "reason": result.failureText]))
    }

    struct Reply: Decodable {
        /// 单位是 Credits。服务器没给 `used` 时 CLI 会补成 0，所以套餐看 `remaining`。
        struct Quota: Decodable { let total, remaining: Decimal }
        /// 团队共用的。`cap` 是个人上限，剩余看共用的还剩多少；用不了时 `available` 是 false。
        struct Shared: Decodable { let used, remaining: Decimal; let available: Bool }
        /// `name` 没有时是空的。
        struct Package: Decodable { let name: String; let total, remaining: Decimal; let available: Bool }
        struct Usage: Decodable {
            let userId: String?
            let expiresAt: FlexNumber?
            let userQuota, addOnQuota: Quota?
            let orgResourcePackage: Shared?
            let dedicatedResourcePackages: [Package]?
        }
        struct Content: Decodable {
            /// 没登录、版本太旧或服务不可用时是 null。
            let usage: Usage?
            let usage_error: String?
        }
        struct Response: Decodable { let response: Content?; let error: String? }
        let response: Response
    }

    /// 第二项是用户编号。没有重置时间，`expiresAt` 是套餐到期，不能当成重置；到期后余量作废，历史照记。
    func parse(_ data: Data, now: Date) throws -> (ProviderSnapshot, user: String?) {
        let reply = try QuotaJSON.decode(Reply.self, from: data, what: LocalizedMessage("provider.payload.quota", ["provider": "Qoder"])).response
        if let reason = reply.error ?? reply.response?.usage_error {
            throw ProviderError.toolFailed(LocalizedMessage("error.vendorReply", ["provider": "Qoder", "reason": reason]))
        }
        let usage = reply.response?.usage
        // 加量包和专用资源包是一次买断的点数，不按周期重置：只列数字，不画环，也就不记历史。
        var quotas: [(ring: String?, name: LocalizedMessage, total: Decimal, left: Decimal)] = []
        if let plan = usage?.userQuota { quotas.append(("plan", LocalizedMessage("window.plan"), plan.total, plan.remaining)) }
        if let shared = usage?.orgResourcePackage {
            let left = shared.available ? shared.remaining : 0
            quotas.append(("organization", LocalizedMessage("provider.qoder.organization"), shared.used + left, left)) // 总量和官方面板一样算
        }
        if let addOn = usage?.addOnQuota { quotas.append((nil, LocalizedMessage("provider.qoder.addOn"), addOn.total, addOn.remaining)) }
        let packages = (usage?.dedicatedResourcePackages ?? []).filter(\.available)
        for (index, package) in packages.enumerated() {
            let name: LocalizedMessage = if package.name.isEmpty { LocalizedMessage("provider.qoder.package", ["number": index + 1]) }
                else if packages.count(where: { $0.name == package.name }) > 1 { .verbatim("\(package.name) \(index + 1)") }
                else { .verbatim(package.name) }
            quotas.append((nil, name, package.total, package.remaining))
        }
        var snapshot = ProviderSnapshot(fetchedAt: now, quotaBalances: [])
        for quota in quotas where quota.total > 0 {
            let used = quota.total - quota.left
            let expiry = quota.ring == "plan" ? QuotaDates.epochMillis(usage?.expiresAt?.value) : nil
            if let id = quota.ring {
                snapshot.windows.append(QuotaWindow(id: id, label: quota.name, usedPercent: NSDecimalNumber(decimal: used / quota.total * 100).doubleValue,
                                                    resetsAt: nil, duration: nil, expiresAt: expiry, renews: expiry == nil ? nil : true))
            }
            snapshot.quotaBalances?.append(.init(kind: quota.ring == "plan" ? .included : .total, unit: "credits", value: quota.left, expiresAt: expiry))
            snapshot.balances.append(Balance(label: LocalizedMessage("provider.copilot.used", ["name": quota.name]),
                                             value: .verbatim("\(MoneyFormat.credits(used)) / \(MoneyFormat.credits(quota.total)) Credits"), detail: nil))
        }
        snapshot.markUnreliable(descriptor)
        if snapshot.balances.isEmpty { throw ProviderError.vendor(LocalizedMessage("provider.cli.noQuota", ["provider": "Qoder"])) }
        return (snapshot, usage?.userId)
    }
}
