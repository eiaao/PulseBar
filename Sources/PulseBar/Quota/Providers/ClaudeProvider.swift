import Foundation

/// Claude：读 Claude Code 的 OAuth 登录（只读），请求 `/api/oauth/usage`。
/// 裸 `/api/oauth/usage` 按用户配置的 1–15 分钟周期（及手动刷新）请求；
/// 带 `?cedar_ember=1` 的重置卡查询限流极严，后台满 60 分钟、手动刷新满 15 分钟才附带一次，其余时候沿用上次重置卡缓存。
struct ClaudeProvider: QuotaProvider {
    static let resetOption = "resetCredits"
    /// 后台自动刷新时，两次 `?cedar_ember=1` 查询的最小间隔。
    static let backgroundResetInterval: TimeInterval = 60 * 60
    /// 手动强制刷新时，两次 `?cedar_ember=1` 查询的最小间隔。
    static let manualResetInterval: TimeInterval = 15 * 60

    private static let credentialsPath = "~/.claude/.credentials.json"
    private static let keychainService = "Claude Code-credentials"
    private static let cliCandidates = ["~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "~/.claude/local/claude"]
    /// 读不到本机 claude 版本时用的版本号。服务端会核对版本（`cli_version`），太旧就不返回重置卡。
    private static let fallbackVersion = "2.1.340"

    let descriptor = ProviderDescriptor(
        id: "claude",
        name: "Claude",
        brandID: "claude",
        kind: .subscription,
        summary: "5 小时、每周、模型周额度、Extra usage、重置卡",
        access: .localCredential(disclosures: [
            AccessDisclosure(kind: .file, title: "读取 ~/.claude/.credentials.json",
                             detail: "只读取其中 Claude Code 的登录令牌（accessToken），不修改文件。"),
            AccessDisclosure(kind: .keychain, title: "读取钥匙串条目「Claude Code-credentials」",
                             detail: "上面的文件不存在时（macOS 上通常不存在），通过系统自带的 /usr/bin/security 只读取这一条。系统可能弹框请你允许。"),
            AccessDisclosure(kind: .command, title: "运行 claude --version",
                             detail: "查询重置卡时读取一次本机版本号，用在请求头里。"),
            AccessDisclosure(kind: .network, title: "请求 api.anthropic.com/api/oauth/usage",
                             detail: "额度按配置的 1–15 分钟周期更新（支持随时手动刷新）；限流严格的重置卡参数（cedar_ember=1）后台每小时、手动至少间隔 15 分钟才附带一次。令牌过期时只提示你打开 Claude Code，PulseBar 不会刷新或改写登录信息。"),
        ]),
        regions: [],
        options: [
            ProviderOption(id: ClaudeProvider.resetOption, title: "读取重置卡",
                           detail: "服务端只对 Claude Code 客户端返回重置卡，查询重置卡时会使用 Claude Code 的 User-Agent。关闭后只显示额度。",
                           defaultValue: true),
        ],
        toolCandidates: []
    )

    /// 判断本次刷新是否应该附带 `?cedar_ember=1` 查询重置卡。
    static func shouldQueryResets(
        enabled: Bool,
        previous: ProviderSnapshot?,
        isManual: Bool,
        now: Date
    ) -> Bool {
        guard enabled else { return false }
        guard let lastResetsAt = previous?.resetsFetchedAt else { return true }
        let minAge = isManual ? manualResetInterval : backgroundResetInterval
        return now.timeIntervalSince(lastResetsAt) >= minAge
    }

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let credential = try await loadCredential(now: context.now)
        let withResets = context.source.option(Self.resetOption, default: true)
        let queryResets = Self.shouldQueryResets(
            enabled: withResets,
            previous: context.previousSnapshot,
            isManual: context.isManual,
            now: context.now
        )
        let version = queryResets ? await ClaudeVersionCache.shared.version(candidates: Self.cliCandidates, fallback: Self.fallbackVersion) : Self.fallbackVersion

        var result = try await request(token: credential.token, version: version, withResets: queryResets)
        var resetRejectedFallback = false
        // 带 cedar_ember 被拒（400，或与权限无关的 403）时，去掉它重试一次，额度照样能拿到。
        if queryResets, result.status == 400 || (result.status == 403 && !String(decoding: result.data, as: UTF8.self).contains("user:profile")) {
            result = try await request(token: credential.token, version: version, withResets: false)
            resetRejectedFallback = true
        }
        let data = try HTTP.requireOK(result, authHint: "Claude Code 的登录已失效：打开 Claude Code 运行一次（或重新 /login）后再刷新")
        let usage = try QuotaJSON.decode(UsageResponse.self, from: data, what: "Claude 用量")

        return try buildSnapshot(
            usage: usage,
            plan: credential.plan,
            withResets: withResets,
            queriedResets: queryResets,
            resetRejectedFallback: resetRejectedFallback,
            previous: context.previousSnapshot,
            now: context.now
        )
    }

    func buildSnapshot(
        usage: UsageResponse,
        plan: String?,
        withResets: Bool,
        queriedResets: Bool,
        resetRejectedFallback: Bool = false,
        previous: ProviderSnapshot?,
        now: Date
    ) throws -> ProviderSnapshot {
        var snapshot = ProviderSnapshot(plan: plan, fetchedAt: now)
        snapshot.windows = windows(from: usage)
        if snapshot.windows.isEmpty {
            throw ProviderError.responseChanged("Claude 用量里没有任何额度窗口")
        }
        if let extra = extraUsage(from: usage) { snapshot.balances.append(extra) }

        guard withResets else { return snapshot }

        if queriedResets {
            snapshot.resetsFetchedAt = now
            var notes: [String] = []
            if resetRejectedFallback {
                snapshot.resetCredits = previous?.resetCredits ?? []
                notes.append("重置卡没有返回（服务端拒绝了重置卡查询）")
            } else if let cedar = usage.cedar_ember {
                snapshot.resetCredits = resetCredits(from: cedar, now: now)
                if cedar.eligible != true {
                    notes.append("这个账户目前不能领重置卡（\(cedar.ineligible_reason ?? "未说明原因")）")
                }
            } else {
                snapshot.resetCredits = previous?.resetCredits ?? []
                notes.append("重置卡没有返回")
            }
            snapshot.notes = notes
        } else if let previous {
            snapshot.resetCredits = previous.resetCredits
            snapshot.resetsFetchedAt = previous.resetsFetchedAt
            snapshot.notes = previous.notes
        }
        return snapshot
    }

    // MARK: 凭据

    private struct Credential { let token: String; let plan: String? }

    private struct CredentialFile: Decodable {
        struct OAuth: Decodable {
            let accessToken: String
            let expiresAt: Double?
            let subscriptionType: String?
            let rateLimitTier: String?
        }
        let claudeAiOauth: OAuth?
    }

    private func loadCredential(now: Date) async throws -> Credential {
        let raw: Data
        if let file = try LocalCredentials.readFile(Self.credentialsPath) {
            raw = file
        } else if let text = try await LocalCredentials.keychainPassword(service: Self.keychainService) {
            raw = Data(text.utf8)
        } else {
            throw ProviderError.notConfigured("没有找到 Claude Code 的登录：先安装 Claude Code 并完成登录")
        }
        let file = try QuotaJSON.decode(CredentialFile.self, from: raw, what: "Claude Code 登录信息")
        guard let oauth = file.claudeAiOauth else {
            throw ProviderError.notConfigured("Claude Code 没有用 Claude 账号登录（可能用的是 API key），没有订阅额度可查")
        }
        if let expires = oauth.expiresAt, Date(timeIntervalSince1970: expires / 1000) < now {
            throw ProviderError.authExpired("Claude Code 的登录令牌已过期：打开 Claude Code 运行一次后再刷新")
        }
        return Credential(token: oauth.accessToken, plan: plan(oauth.subscriptionType, tier: oauth.rateLimitTier))
    }

    /// 和 Claude Code 自己的判断一致：max + 20x 档位就是 Ultra。
    private func plan(_ type: String?, tier: String?) -> String? {
        guard let type = type?.lowercased(), !type.isEmpty else { return nil }
        if type == "max" { return tier == "default_claude_max_20x" ? "ULTRA" : "MAX" }
        return type.uppercased()
    }

    private func request(token: String, version: String, withResets: Bool) async throws -> HTTPResult {
        let url = URL(string: "https://api.anthropic.com/api/oauth/usage" + (withResets ? "?cedar_ember=1" : ""))!
        return try await HTTP.get(url, headers: [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": withResets ? "claude-cli/\(version) (external, cli)" : "PulseBar",
        ])
    }

    // MARK: 返回结构

    struct UsageResponse: Decodable {
        struct Window: Decodable { let utilization: Double?; let resets_at: String? }
        struct Limit: Decodable {
            struct Scope: Decodable { struct Model: Decodable { let display_name: String? }; let model: Model? }
            let kind: String?
            let percent: Double?
            let resets_at: String?
            let scope: Scope?
        }
        struct Extra: Decodable {
            let is_enabled: Bool?; let monthly_limit: Double?; let used_credits: Double?; let currency: String?; let decimal_places: Int?
        }
        /// 新版金额：最小单位整数 + 小数位数。
        struct Money: Decodable { let amount_minor: Double; let currency: String?; let exponent: Int? }
        struct Spend: Decodable { let enabled: Bool?; let used: Money?; let limit: Money? }
        struct Cedar: Decodable {
            struct Grant: Decodable {
                let resets_left: Int
                let ends_at: String?
                let starts_at: String?
                let paused: Bool?
                let gives_back_weekly: Bool?
            }
            let eligible: Bool?
            let ineligible_reason: String?
            let grants: [Grant]?
        }
        let five_hour: Window?
        let seven_day: Window?
        let limits: [Limit]?
        let extra_usage: Extra?
        let spend: Spend?
        let cedar_ember: Cedar?
    }

    func windows(from usage: UsageResponse) -> [QuotaWindow] {
        var list: [QuotaWindow] = []
        let weeklyReset = QuotaDates.iso(usage.seven_day?.resets_at)
        // Ultra 没有 5 小时窗口（five_hour 为 null），这是正常情况。
        if let w = usage.five_hour, let used = w.utilization {
            list.append(QuotaWindow(id: "5h", label: "5 小时", usedPercent: used, resetsAt: QuotaDates.iso(w.resets_at), duration: 5 * 3600))
        }
        if let w = usage.seven_day, let used = w.utilization {
            list.append(QuotaWindow(id: "weekly", label: "每周", usedPercent: used, resetsAt: weeklyReset, duration: 7 * 86400))
        }
        var seen = Set<String>()
        for limit in usage.limits ?? [] where limit.kind == "weekly_scoped" {
            guard let percent = limit.percent,
                  let name = limit.scope?.model?.display_name?.split(separator: " ").first.map(String.init),
                  seen.insert(name.lowercased()).inserted else { continue }
            list.append(QuotaWindow(id: "model:\(name.lowercased())", label: "\(name) 周", usedPercent: percent,
                                    resetsAt: QuotaDates.iso(limit.resets_at) ?? weeklyReset, duration: 7 * 86400))
        }
        return list
    }

    /// Extra usage：优先读新版 `spend`（金额为负时视为无效），否则读旧版 `extra_usage`（默认 2 位小数）。
    func extraUsage(from usage: UsageResponse) -> Balance? {
        func amount(_ minor: Double, _ places: Int?) -> Decimal {
            Decimal(minor) / pow(Decimal(10), places ?? 2)
        }
        let used: Decimal, limit: Decimal?, currency: String?
        if let spend = usage.spend, spend.enabled == true, let u = spend.used, u.amount_minor >= 0 {
            used = amount(u.amount_minor, u.exponent)
            limit = spend.limit.map { amount($0.amount_minor, $0.exponent) }
            currency = u.currency
        } else if let extra = usage.extra_usage, extra.is_enabled == true, let u = extra.used_credits {
            used = amount(u, extra.decimal_places)
            limit = extra.monthly_limit.map { amount($0, extra.decimal_places) }
            currency = extra.currency
        } else {
            return nil
        }
        let detail = limit.map { "本月上限 \(MoneyFormat.amount($0, currency: currency))" } ?? "本月不设上限"
        return Balance(label: "Extra usage 已用", value: MoneyFormat.amount(used, currency: currency), detail: detail)
    }

    /// 只数现在能用的：没暂停、已开始、没过期。Fable 重置（gives_back_weekly）单独一组。
    func resetCredits(from cedar: UsageResponse.Cedar, now: Date) -> [ResetCredit] {
        guard cedar.eligible == true else { return [] }
        var groups: [Bool: (count: Int, expiry: Date?)] = [:]
        for grant in cedar.grants ?? [] {
            guard grant.paused != true, grant.resets_left > 0 else { continue }
            if let start = QuotaDates.iso(grant.starts_at), start > now { continue }
            let end = QuotaDates.iso(grant.ends_at)
            if let end, end <= now { continue }
            let fable = grant.gives_back_weekly == true
            var entry = groups[fable] ?? (0, nil)
            entry.count += grant.resets_left
            if let end { entry.expiry = min(entry.expiry ?? end, end) }
            groups[fable] = entry
        }
        var credits: [ResetCredit] = []
        if let g = groups[false] {
            credits.append(ResetCredit(label: "Limit Reset", count: g.count, expiresAt: g.expiry, refills: "刷新 5 小时与每周额度"))
        }
        if let g = groups[true] {
            credits.append(ResetCredit(label: "Fable Reset", count: g.count, expiresAt: g.expiry, refills: "只刷新 Fable 用掉的部分"))
        }
        return credits
    }
}

private actor ClaudeVersionCache {
    static let shared = ClaudeVersionCache()
    private var cached: (version: String, at: Date)?

    func version(candidates: [String], fallback: String) async -> String {
        let now = Date()
        if let cached, now.timeIntervalSince(cached.at) < 3600 {
            return cached.version
        }
        guard let tool = CLIRunner.findTool(custom: nil, candidates: candidates),
              let result = try? await CLIRunner.run(tool, ["--version"], workingDirectory: QuotaPaths.probeDirectory, timeout: 10),
              result.exitCode == 0,
              let detected = result.stdoutText.split(separator: " ").first.map(String.init),
              detected.first?.isNumber == true
        else { return fallback }
        cached = (detected, now)
        return detected
    }
}
