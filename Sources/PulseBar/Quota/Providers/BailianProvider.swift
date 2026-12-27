import Foundation

/// 阿里云百炼的 Coding Plan 和 Token Plan 个人版：只调用官方 CLI `bl`，登录由 bl 自己管。
/// 输出格式见 https://github.com/modelstudioai/cli 的 packages/commands/src/commands/usage/coding-plan.ts 和 token-plan.ts
struct BailianProvider: QuotaProvider {
    /// 官方安装脚本放在第一个位置，其余是 `npm install -g` 的常见位置。
    static let candidates = ["~/.local/bin/bl", "/opt/homebrew/bin/bl", "/usr/local/bin/bl", "~/.npm-global/bin/bl"]

    let descriptor = ProviderDescriptor(
        id: "bailian",
        name: "Aliyun Bailian",
        brandID: "bailian",
        kind: .subscription,
        category: .chinaPlan,
        summary: LocalizedMessage("provider.bailian.summary"),
        access: .localCredential(disclosures: { _ in [
            AccessDisclosure(kind: .command, title: LocalizedMessage("provider.cli.title", ["command": "bl usage coding-plan / token-plan --output json"]), detail: LocalizedMessage("provider.bailian.detail")),
        ] }),
        regions: [],
        options: [],
        toolCandidates: BailianProvider.candidates,
        keywords: ["百炼", "阿里云", "Alibaba Cloud", "Model Studio", "Coding Plan", "Token Plan"], // i18n:allow
        suggestedRefreshMinutes: 10
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        guard let tool = CLIRunner.findTool(custom: context.source.toolPath, candidates: Self.candidates + CLIRunner.nvmCandidates("bl")) else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.cli.notFound", ["tool": "bl", "install": "npm install -g bailian-cli", "login": Self.login]))
        }
        // 先后运行，免得两个 bl 同时续期登录。
        let coding = try await run(tool, "coding-plan"), token = try await run(tool, "token-plan")
        return try parse(coding: coding, token: token, now: Date())
    }

    private static let login = "bl auth login --oauth"

    private func run(_ tool: String, _ plan: String) async throws -> CLIResult {
        // 不设 NO_UPDATE_NOTIFIER 的话，bl 会顺便把自己升级。
        try await CLIRunner.run(tool, ["usage", plan, "--output", "json"], workingDirectory: QuotaPaths.probeDirectory,
                                environment: ["DO_NOT_TRACK": "1", "NO_UPDATE_NOTIFIER": "1"], timeout: 30)
    }

    /// 没有生效的套餐时是 `{}`；某个周期没有数据时，那一段里没有 `percentage`。
    struct CodingPlan: Decodable {
        struct Window: Decodable { let percentage, resetTime: Double? }
        let instanceType: String?
        let per5Hour, perWeek, perBillMonth: Window?
    }

    /// 字段名按周期拼出来，如 `per5HourPercentage`、`per1WeekResetTime`；没有数据时只有 `hasQuotaData: false`。
    struct TokenPlan: Decodable {
        struct Value: Decodable {
            let number: Double?
            init(from decoder: any Decoder) throws {
                let container = try decoder.singleValueContainer()
                number = try (try? container.decode(Bool.self)) == nil ? container.decode(Double.self) : nil
            }
        }
        let fields: [String: Value]
        init(from decoder: any Decoder) throws { fields = try [String: Value](from: decoder) }
    }

    /// 比例是 0–1，时间是毫秒。两个套餐分别查，其中一个失败时另一个照常显示。
    func parse(coding: CLIResult, token: CLIResult, now: Date) throws -> ProviderSnapshot {
        typealias Item = (id: String, seconds: TimeInterval, percentage: Double, resetTime: Double?)
        var plans: [(name: String, items: [Item])] = [], notes: [LocalizedMessage] = [], tier: String?
        if coding.exitCode == 0 {
            let plan = try QuotaJSON.decode(CodingPlan.self, from: coding.stdout, what: LocalizedMessage("provider.payload.output", ["command": "bl usage coding-plan"]))
            tier = plan.instanceType?.capitalized
            plans.append(("Coding Plan", [("5h", 5 * 3600.0, plan.per5Hour), ("weekly", 7 * 86400, plan.perWeek), ("monthly", 30 * 86400, plan.perBillMonth)].compactMap { id, seconds, window in
                window?.percentage.map { (id, seconds, $0, window?.resetTime) }
            }))
        } else { notes.append(try failure(coding, plan: "Coding Plan")) }
        if token.exitCode == 0 {
            let fields = try QuotaJSON.decode(TokenPlan.self, from: token.stdout, what: LocalizedMessage("provider.payload.output", ["command": "bl usage token-plan"])).fields
            let hours: [String: Double] = ["Hour": 1.0, "Day": 24, "Week": 24 * 7, "Month": 24 * 30]
            plans.append(("Token Plan", fields.compactMap { field, value -> Item? in
                guard let match = field.wholeMatch(of: #/(per(\d+)(Hour|Day|Week|Month))Percentage/#), let used = value.number else { return nil }
                return (String(match.1), Double(match.2)! * hours[String(match.3)]! * 3600, used, fields["\(match.1)ResetTime"]?.number)
            }.sorted { $0.seconds < $1.seconds }))
        } else { notes.append(try failure(token, plan: "Token Plan")) }

        let active = plans.filter { !$0.items.isEmpty }
        if active.isEmpty { throw ProviderError.vendor(notes.first ?? LocalizedMessage("provider.bailian.noPlan")) }
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.plan = active.map(\.name) == ["Coding Plan"] ? tier : nil
        snapshot.notes = notes
        snapshot.windows = active.flatMap { plan in plan.items.map { item in
            // 月的长度不固定，不用来算是否超速。
            QuotaWindow(id: "\(plan.name)-\(item.id)", label: WindowNaming.label(forDuration: item.seconds, name: active.count > 1 ? .verbatim(plan.name) : nil),
                        usedPercent: item.percentage * 100, resetsAt: QuotaDates.epochMillis(item.resetTime), duration: item.seconds < 27 * 86400 ? item.seconds : nil)
        } }
        return snapshot
    }

    /// 没登录时直接报错，因为两个套餐共用一个登录；其他错误只影响这一个套餐。原因是 stderr 里的 JSON。
    private func failure(_ result: CLIResult, plan: String) throws -> LocalizedMessage {
        struct Reply: Decodable {
            struct Reason: Decodable { let message: String }
            let error: Reason
        }
        if result.exitCode == 3 { throw ProviderError.authExpired(LocalizedMessage("provider.cli.signedOut", ["provider": "bl", "command": Self.login])) }
        let reason = (try? JSONDecoder().decode(Reply.self, from: result.stderr))?.error.message ?? result.failureText
        return LocalizedMessage("error.vendorReply", ["provider": plan, "reason": reason])
    }
}
