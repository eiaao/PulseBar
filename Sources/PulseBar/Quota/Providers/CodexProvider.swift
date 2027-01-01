import Foundation

/// Codex：读 Codex CLI 的 auth.json（只读），请求 ChatGPT 的 `wham/usage`。
struct CodexProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "codex",
        name: "Codex",
        brandID: "codex",
        kind: .subscription,
        category: .codingTool,
        summary: LocalizedMessage("provider.codex.summary"),
        access: .localCredential(disclosures: { root in [
            AccessDisclosure(kind: .file, title: LocalizedMessage("provider.codex.file.title", ["path": QuotaPaths.abbreviate(CodexProvider.authPath(root))]),
                             detail: LocalizedMessage("provider.codex.file.detail")),
            AccessDisclosure(kind: .network, title: LocalizedMessage("provider.codex.usage.title"),
                             detail: LocalizedMessage("provider.codex.usage.detail")),
            AccessDisclosure(kind: .network, title: LocalizedMessage("provider.codex.resets.title"),
                             detail: LocalizedMessage("provider.codex.resets.detail")),
        ] }),
        regions: [],
        options: [],
        toolCandidates: [],
        defaultRoot: CodexProvider.defaultRoot(),
        keywords: ["OpenAI", "ChatGPT"]
    )

    /// 额度和用量日志都从这里读：设置了 `CODEX_HOME` 就用它。
    static func defaultRoot(home: URL = .homeDirectory, environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        guard let custom = environment["CODEX_HOME"], !custom.isEmpty else { return home.appending(path: ".codex").path }
        return URL(filePath: QuotaPaths.expand(custom)).standardizedFileURL.path
    }

    private static func authPath(_ root: String) -> String { root + "/auth.json" }

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let auth = try loadAuth(root: context.source.root ?? Self.defaultRoot())
        let headers = baseHeaders(auth)
        let usageResult = try await HTTP.get(URL(string: "https://chatgpt.com/backend-api/wham/usage")!, headers: headers)
        let data = try HTTP.requireOK(usageResult, authHint: LocalizedMessage("provider.codex.loginInvalid"))
        let usage = try QuotaJSON.decode(UsageResponse.self, from: data, what: LocalizedMessage("provider.payload.usage", ["provider": "Codex"]))

        var snapshot = try reading(from: usage, now: Date())
        snapshot.accountKey = context.accountKey(auth.account)
        if usage.rate_limit_reset_credits?.available_count != nil {
            snapshot.resetsReadAt = snapshot.fetchedAt
        } else if context.isSyncing {
            snapshot.keepResets(from: context.previousSnapshot)
        }
        if let count = usage.rate_limit_reset_credits?.available_count, count.value > 0 {
            var expiry: Date?
            do {
                expiry = try await earliestResetExpiry(headers: headers)
            } catch let error as ProviderError {
                snapshot.notes.append(LocalizedMessage("provider.credit.expiryUnreadable", ["reason": error.message]))
            }
            snapshot.resetCredits = [ResetCredit(
                label: LocalizedMessage("provider.credit.reset"), count: Int(count.value), expiresAt: expiry, refills: LocalizedMessage("provider.credit.refillsAll")
            )]
        }
        return snapshot
    }

    // MARK: 凭据

    private struct AuthFile: Decodable {
        struct Tokens: Decodable { let access_token: String; let account_id: String?; let id_token: String? }
        let tokens: Tokens?
    }

    private struct Auth { let token: String; let accountID: String?; let account: String? }

    private func loadAuth(root: String) throws -> Auth {
        let path = Self.authPath(root)
        guard let raw = try LocalCredentials.readFile(path) else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.codex.notFound", ["path": QuotaPaths.abbreviate(path)]))
        }
        let file = try QuotaJSON.decode(AuthFile.self, from: raw, what: LocalizedMessage("provider.payload.login", ["provider": "Codex"]))
        guard let tokens = file.tokens else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.codex.noSubscription"))
        }
        return Auth(token: tokens.access_token, accountID: tokens.account_id, account: Self.account(idToken: tokens.id_token, accountID: tokens.account_id))
    }

    /// 用户加工作区：同一个人在两个工作区里的额度是分开的。
    static func account(idToken: String?, accountID: String?) -> String? {
        let claims = idToken.flatMap(LocalCredentials.jwtPayload)?["https://api.openai.com/auth"] as? [String: Any]
        guard let user = claims?["chatgpt_user_id"] as? String, !user.isEmpty, let accountID, !accountID.isEmpty else { return nil }
        return "\(user)/\(accountID)"
    }

    private func baseHeaders(_ auth: Auth) -> [String: String] {
        var headers = ["Authorization": "Bearer \(auth.token)", "Accept": "application/json", "User-Agent": "PulseBar"]
        if let id = auth.accountID, !id.isEmpty { headers["ChatGPT-Account-Id"] = id }
        return headers
    }

    // MARK: 返回结构

    struct UsageResponse: Decodable {
        struct Window: Decodable {
            let used_percent: FlexNumber?
            let reset_at: FlexNumber?
            let reset_after_seconds: FlexNumber?
            let limit_window_seconds: FlexNumber?
        }
        struct RateLimit: Decodable { let primary_window: Window?; let secondary_window: Window? }
        struct Additional: Decodable { let limit_name: String?; let rate_limit: RateLimit? }
        struct Credits: Decodable { let has_credits: Bool?; let unlimited: Bool?; let balance: FlexDecimal? }
        struct ResetSummary: Decodable { let available_count: FlexNumber? }
        let rate_limit: RateLimit?
        let additional_rate_limits: [Additional]?
        let plan_type: String?
        let credits: Credits?
        let rate_limit_reset_credits: ResetSummary?
    }

    func reading(from usage: UsageResponse, now: Date) throws -> ProviderSnapshot {
        var snapshot = ProviderSnapshot(plan: usage.plan_type?.uppercased(), fetchedAt: now)
        snapshot.windows = windows(from: usage, now: now)
        if snapshot.windows.isEmpty, usage.plan_type?.lowercased() != "free" {
            throw ProviderError.responseChanged(LocalizedMessage("provider.codex.noWindows"))
        }
        if let credits = usage.credits {
            if credits.unlimited == true {
                snapshot.balances.append(Balance(label: .verbatim("Credits"), value: LocalizedMessage("provider.codex.creditsUnlimited"), detail: nil))
            } else if credits.has_credits == true, let balance = credits.balance {
                snapshot.quotaBalances = [.init(kind: .total, unit: "credits", value: balance.value)]
                let amount = Self.creditFormatter.string(from: balance.value as NSDecimalNumber) ?? balance.value.description
                snapshot.balances.append(Balance(label: .verbatim("Credits"), value: .verbatim(amount), detail: LocalizedMessage("provider.codex.creditsDetail")))
            }
        }
        return snapshot
    }

    func windows(from usage: UsageResponse, now: Date = Date()) -> [QuotaWindow] {
        var list: [QuotaWindow] = []
        // 主窗口通常是 5 小时，次窗口是每周；但 Pro 的主窗口就是每周。缺长度时按位置补默认值。
        let slots: [(UsageResponse.Window?, TimeInterval, String)] = [
            (usage.rate_limit?.primary_window, 5 * 3600, "primary"),
            (usage.rate_limit?.secondary_window, 7 * 86400, "secondary"),
        ]
        for (window, fallback, id) in slots {
            guard let window, let made = make(window, id: id, name: nil, fallback: fallback, now: now) else { continue }
            list.append(made)
        }
        for extra in usage.additional_rate_limits ?? [] {
            // 这个名字是窗口 id 的一部分，历史记录按它查，不能跟着语言变。
            let name = extra.limit_name?.replacingOccurrences(of: "_", with: " ") ?? "额外" // i18n:allow
            let short = name.lowercased().contains("spark") ? "Spark" : name
            let title: LocalizedMessage = extra.limit_name == nil ? LocalizedMessage("provider.codex.extraName") : .verbatim(short)
            for (window, fallback, id) in [(extra.rate_limit?.primary_window, 5 * 3600.0, "p"), (extra.rate_limit?.secondary_window, 7 * 86400.0, "s")] {
                guard let window, let made = make(window, id: "\(short)-\(id)", name: title, fallback: fallback, now: now) else { continue }
                list.append(made)
            }
        }
        return list
    }

    private func make(_ w: UsageResponse.Window, id: String, name: LocalizedMessage?, fallback: TimeInterval, now: Date) -> QuotaWindow? {
        guard let used = w.used_percent?.value else { return nil }
        let duration = w.limit_window_seconds?.value ?? fallback
        let reset = QuotaDates.epochSeconds(w.reset_at?.value)
            ?? w.reset_after_seconds.map { now.addingTimeInterval($0.value) }
        return QuotaWindow(id: id, label: WindowNaming.label(forDuration: duration, name: name), usedPercent: used, resetsAt: reset, duration: duration)
    }

    // MARK: 重置卡明细

    private struct ResetList: Decodable {
        struct Credit: Decodable {
            let status: String?
            let expires_at: ExpiryValue?
        }
        let credits: [Credit]?
    }

    /// `expires_at` 可能是 ISO 字符串，也可能是秒级时间戳。
    private struct ExpiryValue: Decodable {
        let date: Date?
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self) { date = QuotaDates.iso(s) ?? Double(s).flatMap(QuotaDates.epochSeconds) }
            else { date = QuotaDates.epochSeconds(try c.decode(Double.self)) }
        }
    }

    private func earliestResetExpiry(headers: [String: String]) async throws -> Date? {
        var h = headers
        h["OpenAI-Beta"] = "codex-1"
        h["originator"] = "Codex Desktop"
        let result = try await HTTP.get(URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")!, headers: h, timeout: 10)
        let data = try HTTP.requireOK(result, authHint: LocalizedMessage("provider.codex.loginInvalidShort"))
        let list = try QuotaJSON.decode(ResetList.self, from: data, what: LocalizedMessage("provider.payload.resets", ["provider": "Codex"]))
        return (list.credits ?? [])
            .filter { $0.status == nil || $0.status == "available" }
            .compactMap { $0.expires_at?.date }
            .min()
    }

    private static let creditFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        f.roundingMode = .floor
        return f
    }()
}
