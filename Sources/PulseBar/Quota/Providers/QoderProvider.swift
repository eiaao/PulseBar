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
        summary: LocalizedMessage("provider.qoder.summary"),
        access: .localCredential(disclosures: { _ in [
            AccessDisclosure(kind: .command, title: LocalizedMessage("provider.cli.title", ["command": "qodercli --print --input-format stream-json"]), detail: LocalizedMessage("provider.qoder.detail")),
        ] }),
        regions: [],
        options: [],
        toolCandidates: QoderProvider.candidates,
        keywords: ["qodercli"],
        suggestedRefreshMinutes: 10
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        guard let tool = CLIRunner.findTool(custom: context.source.toolPath, candidates: Self.candidates + CLIRunner.nvmCandidates("qodercli")) else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.cli.notFound", ["tool": "qodercli", "install": "npm install -g @qoder-ai/qodercli", "login": Self.login]))
        }
        let result = try await CLIRunner.run(tool, ["--print", "--output-format", "stream-json", "--input-format", "stream-json", "--no-session-persistence"],
                                             workingDirectory: QuotaPaths.probeDirectory, timeout: 30, dialogue: Self.dialogue)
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
        /// 单位是 Credits。团队资源包的总量叫 `cap`。
        struct Quota: Decodable { let total, cap, used: Double? }
        struct Package: Decodable { let name: String?; let total, used: Double?; let available: Bool? }
        struct Usage: Decodable {
            let userId: String?
            let userQuota, addOnQuota, orgResourcePackage: Quota?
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

    /// 第二项是用户编号。百分比用已用和总量自己算；没有重置时间，`expiresAt` 是套餐到期，不能当成重置。
    func parse(_ data: Data, now: Date) throws -> (ProviderSnapshot, user: String?) {
        let reply = try QuotaJSON.decode(Reply.self, from: data, what: LocalizedMessage("provider.payload.quota", ["provider": "Qoder"])).response
        if let reason = reply.error ?? reply.response?.usage_error {
            throw ProviderError.toolFailed(LocalizedMessage("error.vendorReply", ["provider": "Qoder", "reason": reason]))
        }
        let usage = reply.response?.usage
        // 加量包和专用资源包是一次买断的点数，不按周期重置：只列数字，不画环，也就不记历史。
        var quotas: [(ring: String?, name: LocalizedMessage, total: Double?, used: Double?)] = [
            ("plan", LocalizedMessage("window.plan"), usage?.userQuota?.total, usage?.userQuota?.used),
            ("organization", LocalizedMessage("provider.qoder.organization"), usage?.orgResourcePackage?.cap, usage?.orgResourcePackage?.used),
            (nil, LocalizedMessage("provider.qoder.addOn"), usage?.addOnQuota?.total, usage?.addOnQuota?.used),
        ]
        for (index, package) in (usage?.dedicatedResourcePackages ?? []).enumerated() where package.available != false {
            quotas.append((nil, package.name.map(LocalizedMessage.verbatim) ?? LocalizedMessage("provider.qoder.package", ["number": index + 1]), package.total, package.used))
        }
        var snapshot = ProviderSnapshot(fetchedAt: now)
        for quota in quotas {
            guard let total = quota.total, let used = quota.used, total > 0 else { continue }
            if let id = quota.ring { snapshot.windows.append(QuotaWindow(id: id, label: quota.name, usedPercent: used / total * 100, resetsAt: nil, duration: nil)) }
            let label = LocalizedMessage("provider.copilot.used", ["name": quota.name])
            if !snapshot.balances.contains(where: { $0.label == label }) {
                snapshot.balances.append(Balance(label: label, value: .verbatim("\(Self.credits(used)) / \(Self.credits(total)) Credits"), detail: nil))
            }
        }
        if snapshot.balances.isEmpty { throw ProviderError.vendor(LocalizedMessage("provider.cli.noQuota", ["provider": "Qoder"])) }
        return (snapshot, usage?.userId)
    }

    private static func credits(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US")))
    }
}
