import Foundation

/// 终端里的 Grok（SuperGrok 等订阅）：启动用户装的 `grok`，用它给编辑器用的本机协议问一次额度就退出。不建会话，不发提问，登录由它自己管。
/// 方法没写进公开文档，格式取自官方开源代码：https://github.com/xai-org/grok-build 的 crates/codegen/xai-grok-shell/src/extensions/billing.rs
struct GrokCLIProvider: QuotaProvider {
    /// 官方安装脚本放在第一个位置，其余是 `npm install -g` 的常见位置。
    static let candidates = ["~/.grok/bin/grok", "~/.local/bin/grok", "/opt/homebrew/bin/grok", "/usr/local/bin/grok", "~/.npm-global/bin/grok"]

    let descriptor = ProviderDescriptor(
        id: "grokcli",
        name: "Grok CLI",
        brandID: "grok",
        kind: .subscription,
        category: .codingTool,
        summary: LocalizedMessage("provider.grokcli.summary"),
        access: .localCredential(disclosures: { _ in [
            AccessDisclosure(kind: .command, title: LocalizedMessage("provider.cli.title", ["command": "grok agent stdio"]), detail: LocalizedMessage("provider.grokcli.detail")),
        ] }),
        regions: [],
        options: [],
        toolCandidates: GrokCLIProvider.candidates,
        keywords: ["xAI", "SuperGrok"],
        suggestedRefreshMinutes: 10
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        guard let tool = CLIRunner.findTool(custom: context.source.toolPath, candidates: Self.candidates + CLIRunner.nvmCandidates("grok")) else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.cli.notFound", ["tool": "grok", "install": "npm install -g @xai-official/grok", "login": Self.login]))
        }
        let result = try await CLIRunner.run(tool, ["--no-auto-update", "agent", "stdio"], workingDirectory: QuotaPaths.probeDirectory, timeout: 30, dialogue: Self.dialogue)
        guard let reply = Self.reply(to: Self.billingID, in: result.stdout) else {
            throw ProviderError.toolFailed(LocalizedMessage("error.vendorReply", ["provider": "Grok CLI", "reason": result.failureText]))
        }
        return try parse(reply, now: Date())
    }

    private static let login = "grok login", billingID = 2

    static let dialogue = CLIDialogue(
        requests: [
            Data((#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false}}}"# + "\n").utf8),
            Data((#"{"jsonrpc":"2.0","id":2,"method":"_x.ai/billing","params":{}}"# + "\n").utf8),
        ],
        progress: { index, output in reply(to: index + 1, in: output) == nil ? .waiting : .next }
    )

    /// 中间会夹着通知，它也可能反过来发请求，那些都带着 `method`。
    static func reply(to id: Int, in output: Data) -> Data? {
        struct Envelope: Decodable { let id: Int?; let method: String? }
        return output.firstLine { (message: Envelope) in message.id == id && message.method == nil }
    }

    struct Reply: Decodable {
        struct Failure: Decodable { let code: Int; let message: String }
        /// 美分；是 0 时整个对象可能写成 `{}`。预付余额按记账习惯可能是负数，官方客户端显示时都取绝对值。
        struct Cents: Decodable {
            let val: Double?
            var amount: Double { abs(val ?? 0) / 100 }
        }
        struct Period: Decodable { let type, start, end: String? }
        struct Config: Decodable {
            /// 0–100；没有就是不知道，不是 0。
            let creditUsagePercent: Double?
            let currentPeriod: Period?
            let prepaidBalance, onDemandCap, onDemandUsed: Cents?
        }
        struct Billing: Decodable { let config: Config?; let subscription_tier: String? }
        let result: Billing?
        let error: Failure?
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let reply = try QuotaJSON.decode(Reply.self, from: data, what: LocalizedMessage("provider.payload.quota", ["provider": "Grok CLI"]))
        if let error = reply.error {
            if error.code == -32000 { throw ProviderError.authExpired(LocalizedMessage("provider.cli.signedOut", ["provider": "grok", "command": Self.login])) }
            throw ProviderError.toolFailed(LocalizedMessage("error.vendorReply", ["provider": "Grok CLI", "reason": error.message]))
        }
        let config = reply.result?.config
        var snapshot = ProviderSnapshot(plan: reply.result?.subscription_tier, fetchedAt: now)
        if let used = config?.creditUsagePercent {
            let period = config?.currentPeriod, start = QuotaDates.iso(period?.start), end = QuotaDates.iso(period?.end)
            let duration = start.flatMap { start in end?.timeIntervalSince(start) }
            let label = switch period?.type {
            case "USAGE_PERIOD_TYPE_WEEKLY": LocalizedMessage("window.weekly")
            case "USAGE_PERIOD_TYPE_MONTHLY": LocalizedMessage("window.monthly")
            default: WindowNaming.label(forDuration: duration)
            }
            snapshot.windows = [QuotaWindow(id: "credits", label: label, usedPercent: used, resetsAt: end, duration: duration)]
        }
        func usd(_ cents: Cents) -> String { MoneyFormat.amount(Decimal(cents.amount), currency: "USD") }
        if let prepaid = config?.prepaidBalance {
            snapshot.balances.append(Balance(label: LocalizedMessage("provider.xai.prepaid"), value: .verbatim(usd(prepaid)), detail: nil))
            snapshot.balanceAmounts = [BalanceAmount(currency: "USD", kind: .toppedUp, value: prepaid.amount)]
        }
        // 上限是 0 就是没开按量付费。
        if let cap = config?.onDemandCap, let used = config?.onDemandUsed, cap.amount > 0 {
            snapshot.balances.append(Balance(label: LocalizedMessage("provider.grokcli.onDemand"), value: .verbatim("\(usd(used)) / \(usd(cap))"), detail: nil))
        }
        if snapshot.windows.isEmpty, snapshot.balances.isEmpty { throw ProviderError.vendor(LocalizedMessage("provider.cli.noQuota", ["provider": "Grok CLI"])) }
        return snapshot
    }

    private typealias Cents = Reply.Cents
}
