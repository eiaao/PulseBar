import Foundation

/// 火山方舟个人版 Agent Plan、Coding Plan：只调用官方 CLI `arkcli usage plan`，登录由 arkcli 自己管。
/// 文档：https://github.com/volcengine/ark-cli 的 skills/arkcli-usage/references/arkcli-usage-plan.md
struct ArkProvider: QuotaProvider {
    /// 官方安装命令放在前两个位置，其余是直接 `npm install -g` 的常见位置。
    static let candidates = ["~/.local/bin/.arkcli-managed/arkcli", "~/.local/bin/arkcli", "/opt/homebrew/bin/arkcli", "/usr/local/bin/arkcli", "~/.npm-global/bin/arkcli"]
    /// 只做个人版；团队版的席位额度不显示。
    private static let plans = [("agent-plan", "Agent Plan"), ("coding-plan", "Coding Plan")]

    let descriptor = ProviderDescriptor(
        id: "ark",
        name: "Volcengine Ark",
        brandID: "volcengine",
        kind: .subscription,
        summary: LocalizedMessage("provider.ark.summary"),
        access: .localCredential(disclosures: { _ in [
            AccessDisclosure(kind: .command, title: LocalizedMessage("provider.ark.command.title"), detail: LocalizedMessage("provider.ark.command.detail")),
        ] }),
        regions: [],
        options: [],
        toolCandidates: ArkProvider.candidates,
        keywords: ["火山方舟", "火山引擎", "豆包", "Doubao", "arkcli", "Coding Plan", "Agent Plan"] // i18n:allow
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        guard let tool = CLIRunner.findTool(custom: context.source.toolPath, candidates: Self.candidates + Self.nvmCandidates()) else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.ark.notFound"))
        }
        let result = try await CLIRunner.run(Self.executable(tool), ["usage", "plan", "--format", "json"], workingDirectory: QuotaPaths.probeDirectory,
                                             environment: ["ARKCLI_NO_UPDATE_NOTIFIER": "1"], timeout: 30)
        guard result.exitCode == 0 else { throw failure(result) }
        var (snapshot, account) = try parse(result.stdout, now: Date())
        snapshot.accountKey = context.accountKey(account)
        return snapshot
    }

    /// nvm 装的 node 每个版本一个目录，应用的 PATH 里没有。
    private static func nvmCandidates() -> [String] {
        let versions = QuotaPaths.expand("~/.nvm/versions/node")
        return ((try? FileManager.default.contentsOfDirectory(atPath: versions)) ?? []).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { "\(versions)/\($0)/bin/arkcli" }
    }

    /// npm 装的 arkcli 是一个 node 脚本，从 Finder 启动的应用往往找不到 node。脚本只是转去运行包里的程序，这里直接运行它。
    static func executable(_ tool: String) -> String {
        #if arch(arm64)
        let (npm, name) = ("arm64", "arkcli-darwin-arm64")
        #else
        let (npm, name) = ("x64", "arkcli-darwin-amd64")
        #endif
        let package = URL(filePath: tool).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        let program = package.appending(path: "node_modules/@volcengine/ark-cli-darwin-\(npm)/bin/\(name)").path
        return FileManager.default.isExecutableFile(atPath: program) ? program : tool
    }

    /// 出错时原因是 stderr 里的 JSON。
    func failure(_ result: CLIResult) -> ProviderError {
        struct Reply: Decodable {
            struct Reason: Decodable { let message: String }
            let error: Reason
        }
        let reason = (try? JSONDecoder().decode(Reply.self, from: result.stderr))?.error.message
            ?? String((result.stderrText + result.stdoutText).trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        if reason.range(of: "not configured|auth login|unauthorized|not logged in|expired", options: [.regularExpression, .caseInsensitive]) != nil {
            return .authExpired(LocalizedMessage("provider.ark.signedOut"))
        }
        return .toolFailed(LocalizedMessage("error.vendorReply", ["provider": "arkcli", "reason": reason]))
    }

    struct Output: Decodable {
        struct Viewer: Decodable { let account_id, user_id: String? }
        struct Item: Decodable {
            struct Period: Decodable {
                let label: String
                let percent: Double
                /// 这个周期还没用过时不给。
                let reset_at: String?
            }
            let product: String
            let tier: String?
            let subscribed: Bool
            let periods: [Period]?
            let error: String?
        }
        let viewer: Viewer
        let items: [Item]
    }

    /// 第二项是账号：主账号编号 / 子用户编号。
    func parse(_ data: Data, now: Date) throws -> (ProviderSnapshot, account: String?) {
        let output = try QuotaJSON.decode(Output.self, from: data, what: LocalizedMessage("provider.payload.output", ["command": "arkcli usage plan"]))
        let mine = Self.plans.compactMap { product, name in output.items.first { $0.product == product && ($0.subscribed || $0.error != nil) }.map { (item: $0, name: name) } }
        var snapshot = ProviderSnapshot(fetchedAt: now)
        let active = mine.filter { $0.item.periods?.isEmpty == false }
        snapshot.plan = active.count == 1 ? active[0].item.tier?.capitalized : nil
        for (item, name) in active {
            for period in item.periods! {
                // Coding Plan 的 session 就是控制台里的“每 5 小时限额”。
                let (id, label, duration): (String, String, TimeInterval?) = switch period.label {
                case "5h", "session": ("5h", "fiveHour", 5 * 3600)
                case "weekly": ("weekly", "weekly", 7 * 86400)
                case "monthly": ("monthly", "monthly", nil)
                default: (period.label, "generic", nil)
                }
                snapshot.windows.append(QuotaWindow(
                    id: "\(item.product)-\(id)",
                    label: active.count > 1 ? LocalizedMessage("window.scoped.\(label)", ["name": name]) : LocalizedMessage("window.\(label)"),
                    usedPercent: period.percent, resetsAt: QuotaDates.iso(period.reset_at), duration: duration))
            }
        }
        // 两个套餐分别查，其中一个失败时另一个照常显示。
        let errors = mine.compactMap { plan in plan.item.error.map { LocalizedMessage("error.vendorReply", ["provider": plan.name, "reason": $0]) } }
        if snapshot.windows.isEmpty { throw ProviderError.vendor(errors.first ?? LocalizedMessage("provider.ark.noPlan")) }
        snapshot.notes = errors
        let account = output.viewer.account_id.flatMap { $0.isEmpty ? nil : "\($0)/\(output.viewer.user_id ?? "")" }
        return (snapshot, account)
    }
}
