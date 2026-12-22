import Foundation

/// Codex：读 Codex CLI 的 auth.json（只读），请求 ChatGPT 的 `wham/usage`。
struct CodexProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "codex",
        name: "Codex",
        brandID: "codex",
        kind: .subscription,
        summary: "5 小时、每周、额外额度、Credits、重置卡",
        access: .localCredential(disclosures: [
            AccessDisclosure(kind: .file, title: "读取 ~/.codex/auth.json",
                             detail: "只读取 Codex CLI 的登录令牌和账户 ID（设置了 CODEX_HOME 时读那里）。不修改文件、不刷新令牌。"),
            AccessDisclosure(kind: .network, title: "请求 chatgpt.com/backend-api/wham/usage",
                             detail: "读取额度窗口、Credits 和重置卡数量。"),
            AccessDisclosure(kind: .network, title: "请求 chatgpt.com/backend-api/wham/rate-limit-reset-credits",
                             detail: "有重置卡时才请求，用来读每张卡的到期时间。这个请求会使用 Codex 桌面版的客户端标识。"),
        ]),
        regions: [],
        options: [],
        toolCandidates: []
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let auth = try loadAuth()
        let headers = baseHeaders(auth)
        let usageResult = try await HTTP.get(URL(string: "https://chatgpt.com/backend-api/wham/usage")!, headers: headers)
        let data = try HTTP.requireOK(usageResult, authHint: "Codex 的登录已失效：在终端运行一次 codex（或重新 codex login）后再刷新")
        let usage = try QuotaJSON.decode(UsageResponse.self, from: data, what: "Codex 用量")

        var snapshot = ProviderSnapshot(plan: usage.plan_type?.uppercased(), fetchedAt: context.now)
        snapshot.windows = windows(from: usage)
        if snapshot.windows.isEmpty, usage.plan_type?.lowercased() != "free" {
            throw ProviderError.responseChanged("Codex 用量里没有额度窗口")
        }
        if let credits = usage.credits {
            if credits.unlimited == true {
                snapshot.balances.append(Balance(label: "Credits", value: "不限", detail: nil))
            } else if credits.has_credits == true, let balance = credits.balance {
                snapshot.balances.append(Balance(label: "Credits", value: Self.creditFormatter.string(from: NSNumber(value: balance.value.rounded(.down))) ?? "\(Int(balance.value))", detail: "单位是 credit，不是美元"))
            }
        }
        if let count = usage.rate_limit_reset_credits?.available_count, count.value > 0 {
            do {
                let expiry = try await earliestResetExpiry(headers: headers)
                snapshot.resetCredits = [ResetCredit(label: "重置卡", count: Int(count.value), expiresAt: expiry, refills: "刷新当前全部额度")]
            } catch let error as ProviderError {
                snapshot.resetCredits = [ResetCredit(label: "重置卡", count: Int(count.value), expiresAt: nil, refills: "刷新当前全部额度")]
                snapshot.notes.append("重置卡到期时间没读到：\(error.localizedDescription)")
            }
        }
        return snapshot
    }

    // MARK: 凭据

    private struct AuthFile: Decodable {
        struct Tokens: Decodable { let access_token: String; let account_id: String? }
        let tokens: Tokens?
    }

    private struct Auth { let token: String; let accountID: String? }

    private func loadAuth() throws -> Auth {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? "~/.codex"
        let path = (home as NSString).appendingPathComponent("auth.json")
        guard let raw = try LocalCredentials.readFile(path) else {
            throw ProviderError.notConfigured("没有找到 \(path)：先在终端运行 codex 并用 ChatGPT 账号登录。如果 Codex 把登录存进了钥匙串（cli_auth_credentials_store = keyring），目前还不支持")
        }
        let file = try QuotaJSON.decode(AuthFile.self, from: raw, what: "Codex 登录信息")
        guard let tokens = file.tokens else {
            throw ProviderError.notConfigured("Codex 没有用 ChatGPT 账号登录（可能用的是 API key），没有订阅额度可查")
        }
        return Auth(token: tokens.access_token, accountID: tokens.account_id)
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
        struct Credits: Decodable { let has_credits: Bool?; let unlimited: Bool?; let balance: FlexNumber? }
        struct ResetSummary: Decodable { let available_count: FlexNumber? }
        let rate_limit: RateLimit?
        let additional_rate_limits: [Additional]?
        let plan_type: String?
        let credits: Credits?
        let rate_limit_reset_credits: ResetSummary?
    }

    func windows(from usage: UsageResponse, now: Date = Date()) -> [QuotaWindow] {
        var list: [QuotaWindow] = []
        // 主窗口通常是 5 小时，次窗口是每周；但 Pro 的主窗口就是每周。缺长度时按位置补默认值。
        let slots: [(UsageResponse.Window?, TimeInterval, String)] = [
            (usage.rate_limit?.primary_window, 5 * 3600, "primary"),
            (usage.rate_limit?.secondary_window, 7 * 86400, "secondary"),
        ]
        for (window, fallback, id) in slots {
            guard let window, let made = make(window, id: id, prefix: nil, fallback: fallback, now: now) else { continue }
            list.append(made)
        }
        for extra in usage.additional_rate_limits ?? [] {
            let name = (extra.limit_name ?? "额外").replacingOccurrences(of: "_", with: " ")
            let short = name.lowercased().contains("spark") ? "Spark" : name
            for (window, fallback, id) in [(extra.rate_limit?.primary_window, 5 * 3600.0, "p"), (extra.rate_limit?.secondary_window, 7 * 86400.0, "s")] {
                guard let window, let made = make(window, id: "\(short)-\(id)", prefix: short, fallback: fallback, now: now) else { continue }
                list.append(made)
            }
        }
        return list
    }

    private func make(_ w: UsageResponse.Window, id: String, prefix: String?, fallback: TimeInterval, now: Date) -> QuotaWindow? {
        guard let used = w.used_percent?.value else { return nil }
        let duration = w.limit_window_seconds?.value ?? fallback
        let reset = QuotaDates.epochSeconds(w.reset_at?.value)
            ?? w.reset_after_seconds.map { now.addingTimeInterval($0.value) }
        let label = WindowNaming.label(forDuration: duration)
        return QuotaWindow(id: id, label: prefix.map { "\($0) \(label)" } ?? label, usedPercent: used, resetsAt: reset, duration: duration)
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
        let data = try HTTP.requireOK(result, authHint: "Codex 的登录已失效")
        let list = try QuotaJSON.decode(ResetList.self, from: data, what: "Codex 重置卡")
        return (list.credits ?? [])
            .filter { $0.status == nil || $0.status == "available" }
            .compactMap { $0.expires_at?.date }
            .min()
    }

    private static let creditFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 0
        return f
    }()
}
