import CryptoKit
import Foundation

/// Claude：读 Claude Code 的 OAuth 登录（只读），请求 `/api/oauth/usage`。
/// 裸 `/api/oauth/usage` 按用户配置的 1–15 分钟周期（及手动刷新）请求；
/// 带 `?cedar_ember=1` 的重置卡查询限流极严，后台满 60 分钟、手动刷新满 15 分钟才附带一次，其余时候沿用上次重置卡缓存。
/// 例外：发现刚用了重置卡，旧的张数已经不对，马上补查一次。
struct ClaudeProvider: QuotaProvider {
    static let resetOption = "resetCredits"
    /// 后台自动刷新时，两次 `?cedar_ember=1` 查询的最小间隔。
    static let backgroundResetInterval: TimeInterval = 60 * 60
    /// 手动强制刷新时，两次 `?cedar_ember=1` 查询的最小间隔。
    static let manualResetInterval: TimeInterval = 15 * 60

    static let defaultRoot = QuotaPaths.home.appending(path: ".claude").path
    private static let cliCandidates = ["~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "~/.claude/local/claude"]
    /// 读不到本机 claude 版本时用的版本号。服务端会核对版本（`cli_version`），太旧就不返回重置卡。
    private static let fallbackVersion = "2.1.340"

    let descriptor = ProviderDescriptor(
        id: "claude",
        name: "Claude",
        brandID: "claude",
        kind: .subscription,
        category: .codingTool,
        summary: LocalizedMessage("provider.claude.summary"),
        access: .localCredential(disclosures: { root in [
            AccessDisclosure(kind: .file, title: LocalizedMessage("provider.claude.file.title", ["path": QuotaPaths.abbreviate(ClaudeProvider.credentialsPath(root))]),
                             detail: LocalizedMessage("provider.claude.file.detail")),
            AccessDisclosure(kind: .keychain, title: LocalizedMessage("provider.claude.keychain.title", ["item": ClaudeProvider.keychainService(root)]),
                             detail: LocalizedMessage("provider.claude.keychain.detail")),
            AccessDisclosure(kind: .file, title: LocalizedMessage("provider.claude.file.title", ["path": QuotaPaths.abbreviate(ClaudeProvider.accountPath(root))]),
                             detail: LocalizedMessage("provider.claude.account.detail")),
            AccessDisclosure(kind: .command, title: LocalizedMessage("provider.claude.version.title"),
                             detail: LocalizedMessage("provider.claude.version.detail")),
            AccessDisclosure(kind: .network, title: LocalizedMessage("provider.claude.network.title"),
                             detail: LocalizedMessage("provider.claude.network.detail")),
        ] }),
        regions: [],
        options: [
            ProviderOption(id: ClaudeProvider.resetOption, title: LocalizedMessage("provider.claude.resetOption.title"),
                           detail: LocalizedMessage("provider.claude.resetOption.detail"),
                           defaultValue: true),
        ],
        toolCandidates: [],
        defaultRoot: ClaudeProvider.defaultRoot,
        keywords: ["Anthropic"]
    )

    /// 发一次请求：令牌、要不要带 `?cedar_ember=1`。测试里换成假的回复。
    var request: @Sendable (_ token: String, _ withResets: Bool) async throws -> HTTPResult = ClaudeProvider.requestUsage

    static func credentialsPath(_ root: String) -> String { root + "/.credentials.json" }

    /// 用 `CLAUDE_CONFIG_DIR` 另设目录时，Claude Code 在条目名后面加上目录路径 SHA-256 的前 8 位。
    /// 路径按原样计算：当时写的路径末尾带斜杠的话，条目名不同，这里找不到。
    static func keychainService(_ root: String) -> String {
        let service = "Claude Code-credentials"
        guard root != defaultRoot else { return service }
        let hash = SHA256.hash(data: Data(root.precomposedStringWithCanonicalMapping.utf8))
        return service + "-" + hash.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// 判断本次刷新是否应该附带 `?cedar_ember=1` 查询重置卡。
    static func shouldQueryResets(
        enabled: Bool,
        previous: ProviderSnapshot?,
        isManual: Bool,
        now: Date
    ) -> Bool {
        guard enabled else { return false }
        if previous?.resetsRetryAt != nil { return false } // 等着补查，见 `rereadResets`
        guard let lastResetsAt = previous?.resetsFetchedAt else { return true }
        let minAge = isManual ? manualResetInterval : backgroundResetInterval
        return now.timeIntervalSince(lastResetsAt) >= minAge
    }

    /// 两次读数之间有没有用过重置卡，和周期历史用同一套判断。
    static func usedResetCard(from previous: ProviderSnapshot, to current: ProviderSnapshot) -> Bool {
        current.windows.contains { window in
            guard let old = previous.windows.first(where: { $0.id == window.id }) else { return false }
            var progress = QuotaCycleProgress(used: old.usedPercent, resetsAt: old.resetsAt, duration: old.duration, at: previous.fetchedAt)
            guard progress.contains(used: window.usedPercent, resetsAt: window.resetsAt, duration: window.duration, now: current.fetchedAt) else { return false }
            progress.add(used: window.usedPercent, resetsAt: window.resetsAt, duration: window.duration)
            return progress.resetCardUses > 0
        }
    }

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let credential = try await loadCredential(root: context.source.root ?? Self.defaultRoot, now: context.now)
        let withResets = context.source.option(Self.resetOption, default: true)
        let queryResets = Self.shouldQueryResets(
            enabled: withResets,
            previous: context.previousSnapshot,
            isManual: context.isManual,
            now: context.now
        )
        var result = try await request(credential.token, queryResets)
        var resetRejectedFallback = false
        // 带 cedar_ember 被拒时，去掉它重试一次，额度照样能拿到。
        if queryResets, Self.rejectsResets(result) {
            result = try await request(credential.token, false)
            resetRejectedFallback = true
        }
        let data = try HTTP.requireOK(result, authHint: LocalizedMessage("provider.claude.loginInvalid"))
        let usage = try QuotaJSON.decode(UsageResponse.self, from: data, what: LocalizedMessage("provider.payload.usage", ["provider": "Claude"]))

        var snapshot = try buildSnapshot(
            usage: usage,
            plan: credential.plan,
            withResets: withResets,
            queriedResets: queryResets,
            resetRejectedFallback: resetRejectedFallback,
            previous: context.previousSnapshot,
            now: Date()
        )
        if withResets, !queryResets, let previous = context.previousSnapshot {
            let used = !previous.resetCredits.isEmpty && Self.usedResetCard(from: previous, to: snapshot)
            if used || previous.resetsRetryAt.map({ context.now >= $0 }) == true {
                snapshot = try await rereadResets(token: credential.token, usage: usage, snapshot: snapshot)
            }
        }
        if context.isSyncing { snapshot.accountKey = localAccountKey(context) }
        return snapshot
    }

    /// 用了重置卡以后补查张数。没查到时不显示旧的张数，也不自己扣减：不知道用的是哪种、用了几张。
    /// 额度已经读到了，补查失败不影响它。被限流就等到服务端给的时间，其他失败等下次刷新。
    private func rereadResets(token: String, usage: UsageResponse, snapshot: ProviderSnapshot) async throws -> ProviderSnapshot {
        var pending = snapshot
        pending.resetCredits = []
        pending.notes = [LocalizedMessage("provider.claude.resetsPending")]
        do {
            let result = try await request(token, true)
            let rejected = Self.rejectsResets(result)
            let latest = rejected ? usage : try QuotaJSON.decode(
                UsageResponse.self, from: HTTP.requireOK(result, authHint: LocalizedMessage("provider.claude.loginInvalid")),
                what: LocalizedMessage("provider.payload.usage", ["provider": "Claude"])
            )
            return try buildSnapshot(usage: latest, plan: snapshot.plan, withResets: true, queriedResets: true, resetRejectedFallback: rejected, previous: pending, now: Date())
        } catch let error as ProviderError {
            pending.resetsRetryAt = if case .rateLimited(let at) = error { at } else { pending.fetchedAt }
            return pending
        }
    }

    /// 服务端不接受 `?cedar_ember=1`：400，或与权限无关的 403。
    private static func rejectsResets(_ result: HTTPResult) -> Bool {
        result.status == 400 || (result.status == 403 && !String(decoding: result.data, as: UTF8.self).contains("user:profile"))
    }

    func localAccountKey(_ context: ProviderContext) -> String? { context.accountKey(Self.account(root: context.source.root ?? Self.defaultRoot)) }

    /// Claude Code 把登录的账号写在 `.claude.json` 里：默认目录时在主目录下，另设目录时在那个目录里。
    static func accountPath(_ root: String) -> String { root == defaultRoot ? root + ".json" : root + "/.claude.json" }

    private struct AccountFile: Decodable {
        struct Account: Decodable { let accountUuid: String; let organizationUuid: String }
        let oauthAccount: Account?
    }

    /// 只用来认出是不是同一个账号，读不到不影响额度。
    static func account(root: String) -> String? {
        guard let data = try? Data(contentsOf: URL(filePath: accountPath(root))),
              let account = try? JSONDecoder().decode(AccountFile.self, from: data).oauthAccount else { return nil }
        return "\(account.accountUuid)/\(account.organizationUuid)".lowercased()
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
            throw ProviderError.responseChanged(LocalizedMessage("provider.claude.noWindows"))
        }
        if let extra = extraUsage(from: usage) { snapshot.balances.append(extra) }

        guard withResets else { return snapshot }

        if queriedResets {
            snapshot.resetsFetchedAt = now
            snapshot.resetsReadAt = previous?.resetsReadAt
            var notes: [LocalizedMessage] = []
            if resetRejectedFallback {
                snapshot.resetCredits = previous?.resetCredits ?? []
                notes.append(LocalizedMessage("provider.claude.resetsRejected"))
            } else if let cedar = usage.cedar_ember, let eligible = cedar.eligible {
                snapshot.resetCredits = resetCredits(from: cedar, now: now)
                snapshot.resetsReadAt = now
                if !eligible {
                    notes.append(LocalizedMessage("provider.claude.resetsIneligible", ["reason": cedar.ineligible_reason.map(LocalizedMessage.verbatim) ?? LocalizedMessage("error.noReason")]))
                }
            } else {
                snapshot.resetCredits = previous?.resetCredits ?? []
                notes.append(LocalizedMessage("provider.claude.resetsMissing"))
            }
            snapshot.notes = notes
        } else if let previous {
            snapshot.resetCredits = previous.resetCredits
            snapshot.resetsFetchedAt = previous.resetsFetchedAt
            snapshot.resetsReadAt = previous.resetsReadAt
            snapshot.resetsRetryAt = previous.resetsRetryAt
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

    private func loadCredential(root: String, now: Date) async throws -> Credential {
        let raw: Data
        if let file = try LocalCredentials.readFile(Self.credentialsPath(root)) {
            raw = file
        } else if let text = try await LocalCredentials.keychainPassword(service: Self.keychainService(root)) {
            raw = Data(text.utf8)
        } else {
            throw ProviderError.notConfigured(root == Self.defaultRoot
                ? LocalizedMessage("provider.claude.notFound")
                : LocalizedMessage("provider.claude.notFoundIn", ["path": QuotaPaths.abbreviate(root)]))
        }
        let file = try QuotaJSON.decode(CredentialFile.self, from: raw, what: LocalizedMessage("provider.payload.login", ["provider": "Claude Code"]))
        guard let oauth = file.claudeAiOauth else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.claude.noSubscription"))
        }
        if let expires = oauth.expiresAt, Date(timeIntervalSince1970: expires / 1000) < now {
            throw ProviderError.authExpired(LocalizedMessage("provider.claude.tokenExpired"))
        }
        return Credential(token: oauth.accessToken, plan: plan(oauth.subscriptionType, tier: oauth.rateLimitTier))
    }

    /// 和 Claude Code 自己的判断一致：max + 20x 档位就是 Ultra。
    private func plan(_ type: String?, tier: String?) -> String? {
        guard let type = type?.lowercased(), !type.isEmpty else { return nil }
        if type == "max" { return tier == "default_claude_max_20x" ? "ULTRA" : "MAX" }
        return type.uppercased()
    }

    private static func requestUsage(token: String, withResets: Bool) async throws -> HTTPResult {
        let url = URL(string: "https://api.anthropic.com/api/oauth/usage" + (withResets ? "?cedar_ember=1" : ""))!
        let agent = withResets ? "claude-cli/\(await ClaudeVersionCache.shared.version(candidates: cliCandidates, fallback: fallbackVersion)) (external, cli)" : "PulseBar"
        return try await HTTP.get(url, headers: [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
            "anthropic-beta": "oauth-2025-04-20",
            "User-Agent": agent,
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
            list.append(QuotaWindow(id: "5h", label: LocalizedMessage("window.fiveHour"), usedPercent: used, resetsAt: QuotaDates.iso(w.resets_at), duration: 5 * 3600))
        }
        if let w = usage.seven_day, let used = w.utilization {
            list.append(QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: used, resetsAt: weeklyReset, duration: 7 * 86400))
        }
        var seen = Set<String>()
        for limit in usage.limits ?? [] where limit.kind == "weekly_scoped" {
            guard let percent = limit.percent,
                  let name = limit.scope?.model?.display_name?.split(separator: " ").first.map(String.init),
                  seen.insert(name.lowercased()).inserted else { continue }
            list.append(QuotaWindow(id: "model:\(name.lowercased())", label: LocalizedMessage("window.model.weekly", ["name": name]), usedPercent: percent,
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
        let detail = limit.map { LocalizedMessage("provider.claude.extraLimit", ["amount": MoneyFormat.amount($0, currency: currency)]) } ?? LocalizedMessage("provider.claude.extraUnlimited")
        return Balance(label: LocalizedMessage("provider.claude.extraUsage"), value: .verbatim(MoneyFormat.amount(used, currency: currency)), detail: detail)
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
            credits.append(ResetCredit(label: .verbatim("Limit Reset"), count: g.count, expiresAt: g.expiry, refills: LocalizedMessage("provider.credit.refillsBoth")))
        }
        if let g = groups[true] {
            credits.append(ResetCredit(label: .verbatim("Fable Reset"), count: g.count, expiresAt: g.expiry, refills: LocalizedMessage("provider.credit.refillsFable")))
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
