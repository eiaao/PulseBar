import CommonCrypto
import Foundation

/// Grok Build（2026-11-30 之前叫 Cursor）和 Grok Bot 用同一个账号。改名后登录文件、钥匙串条目和接口都没变，仍叫 Cursor。额度有两种结构：
/// - 旧套餐：Grok Bot 每周，加上 Grok Build 每月。
/// - 合并进 The X Subscription 的账号：只有一个共用的每周额度，月度接口里剩下的是旧数字；超出的部分按月记在 `usage-status`。
///
/// 每周额度 `POST api2.cursor.sh/aiserver.v1.DashboardService/GetSandUsageStatus`，每月额度 `GET cursor.com/api/usage-summary`。
/// 官方只写了额度规则（docs.grok.com 的 usage-limits、legacy-cursor-plans）；`isUnified`、`unified_*` 和 `usage-status` 的字段依据 CodexBar v0.88.3、OpenUsage v0.8.2（都是 MIT）。
/// 令牌只读：先找 Grok Bot 的 sand-secrets.json，再找 Grok Build 的 state.vscdb。两处都是 Electron safeStorage 加密。
struct GrokBotProvider: QuotaProvider {
    static let grokBotSecrets = "~/Library/Application Support/Grok Bot/sand-secrets.json"
    private static let grokBuild = "Grok Build / Cursor"
    static let cursorDatabase = "~/Library/Application Support/Cursor/User/globalStorage/state.vscdb"
    private static let sealedPrefix = "cursor-safe-storage:v1:"

    let descriptor = ProviderDescriptor(
        id: "grokbot",
        name: "Grok Build / Grok Bot",
        brandID: "cursor",
        kind: .subscription,
        category: .codingTool,
        summary: LocalizedMessage("provider.grokbot.summary"),
        access: .localCredential(disclosures: { _ in [
            AccessDisclosure(kind: .file, title: LocalizedMessage("provider.grokbot.file.title"),
                             detail: LocalizedMessage("provider.grokbot.file.detail")),
            AccessDisclosure(kind: .keychain, title: LocalizedMessage("provider.grokbot.keychain.title"),
                             detail: LocalizedMessage("provider.grokbot.keychain.detail")),
            AccessDisclosure(kind: .database, title: LocalizedMessage("provider.grokbot.database.title"),
                             detail: LocalizedMessage("provider.grokbot.database.detail")),
            AccessDisclosure(kind: .network, title: LocalizedMessage("provider.grokbot.network.title"),
                             detail: LocalizedMessage("provider.grokbot.network.detail")),
        ] }),
        regions: [],
        options: [],
        toolCandidates: [],
        installPaths: ["~/Library/Application Support/Grok Bot", "~/Library/Application Support/Cursor"],
        keywords: ["Cursor", "xAI", "The X Subscription"]
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let (token, app) = try await loadToken()
        let payload = LocalCredentials.jwtPayload(token)
        if let exp = payload?["exp"] as? Double, Date(timeIntervalSince1970: exp) <= context.now {
            throw ProviderError.authExpired(LocalizedMessage("provider.grokbot.loginExpired", ["app": app]))
        }
        async let weekly = Result { try await sandUsage(token: token, app: app) }
        async let monthly = Result { try await usageSummary(token: token, payload: payload, app: app) }
        let (w, m) = await (weekly, monthly)

        // 两个读数各自独立：一个失败只记备注，两个都失败才算失败。
        var snapshot = try combine(w, m)
        snapshot.accountKey = context.accountKey(Self.userID(payload))
        return snapshot
    }

    /// 令牌里的 `sub` 形如 `auth0|user_01ABC`，取最后一段。
    static func userID(_ payload: [String: Any]?) -> String? { (payload?["sub"] as? String)?.split(separator: "|").last.map(String.init) }

    /// 一个接口的读数。`isUnified`：账号合并进了 The X Subscription。
    struct Reading {
        var snapshot: ProviderSnapshot
        let isUnified: Bool
    }

    func combine(_ weekly: Result<Reading, any Error>, _ monthly: Result<Reading, any Error>) throws -> ProviderSnapshot {
        switch (weekly, monthly) {
        case (.failure(let error), .failure):
            throw error
        case (.success(let week), .success(let month)):
            var snapshot = week.snapshot
            if !week.isUnified { snapshot.windows += month.snapshot.windows }
            snapshot.balances += month.snapshot.balances
            snapshot.notes += month.snapshot.notes
            snapshot.plan = snapshot.plan ?? month.snapshot.plan
            return snapshot
        case (.success(let week), .failure(let error)):
            var snapshot = week.snapshot
            snapshot.notes.append(LocalizedMessage(week.isUnified ? "provider.grokbot.extraUnreadable" : "provider.grokbot.monthlyUnreadable", ["reason": LocalizedMessage(error)]))
            return snapshot
        case (.failure(let error), .success(let month)):
            if month.isUnified { throw error } // 合并的账号只有每周额度，没读到就是没有额度可看
            var snapshot = month.snapshot
            snapshot.notes.append(LocalizedMessage("provider.grokbot.weeklyUnreadable", ["reason": LocalizedMessage(error)]))
            return snapshot
        }
    }

    // MARK: 每周额度

    struct SandUsage: Decodable {
        let usagePercent: Double?
        let nextResetTimestampUtc: String?
        let hasNonZeroIncludedLimit: Bool?
        let usesPooledEnterpriseAllowance: Bool?
        let grokPlanLabel: String?
        let isUnified: Bool?
    }

    private func sandUsage(token: String, app: String) async throws -> Reading {
        let result = try await HTTP.post(
            URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetSandUsageStatus")!,
            headers: [
                "Authorization": "Bearer \(token)",
                "Content-Type": "application/json",
                "Accept": "application/json",
                "connect-protocol-version": "1",
                "User-Agent": "PulseBar",
            ],
            body: Data("{}".utf8))
        let data = try HTTP.requireOK(result, authHint: LocalizedMessage("provider.grokbot.loginInvalid", ["app": app]))
        return try parseSand(data, now: Date())
    }

    func parseSand(_ data: Data, now: Date) throws -> Reading {
        let usage = try QuotaJSON.decode(SandUsage.self, from: data, what: LocalizedMessage("provider.payload.weekly", ["provider": "Grok Bot"]))
        if usage.usesPooledEnterpriseAllowance == true {
            throw ProviderError.vendor(LocalizedMessage("provider.grokbot.enterprise"))
        }
        if usage.hasNonZeroIncludedLimit == false {
            throw ProviderError.vendor(LocalizedMessage("provider.grokbot.notIncluded"))
        }
        guard let percent = usage.usagePercent, percent >= 0 else {
            throw ProviderError.responseChanged(LocalizedMessage("provider.grokbot.noPercent"))
        }
        let label = usage.grokPlanLabel?.trimmingCharacters(in: .whitespaces)
        var snapshot = ProviderSnapshot(plan: label?.isEmpty == false ? label!.uppercased() : nil, fetchedAt: now)
        let isUnified = usage.isUnified == true
        snapshot.windows = [QuotaWindow(id: "grokbot-weekly", label: LocalizedMessage(isUnified ? "window.weekly" : "window.grokBot.weekly"), usedPercent: min(percent, 100),
                                        resetsAt: Self.resetDate(usage.nextResetTimestampUtc), duration: 7 * 86400)]
        return Reading(snapshot: snapshot, isUnified: isUnified)
    }

    /// Connect-RPC 的时间可能是 ISO 字符串，也可能是毫秒数字的字符串。
    private static func resetDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        if let date = QuotaDates.iso(raw) { return date }
        guard let number = Double(raw) else { return nil }
        return number > 1e11 ? QuotaDates.epochMillis(number) : QuotaDates.epochSeconds(number)
    }

    // MARK: Grok Build 本月额度

    private func usageSummary(token: String, payload: [String: Any]?, app: String) async throws -> Reading {
        guard let userID = Self.userID(payload), !userID.isEmpty else {
            throw ProviderError.authExpired(LocalizedMessage("provider.grokbot.noUserID", ["app": app]))
        }
        func get(_ path: String) async throws -> Data {
            let result = try await HTTP.get(URL(string: "https://cursor.com/api/\(path)")!, headers: [
                "Cookie": "WorkosCursorSessionToken=\(userID)%3A%3A\(token)",
                "Accept": "application/json",
                "User-Agent": "PulseBar",
            ])
            return try HTTP.requireOK(result, authHint: LocalizedMessage("provider.grokbot.loginInvalid", ["app": app]))
        }
        let summary = try decodeSummary(try await get("usage-summary"))
        guard summary.isUnified else { return Reading(snapshot: try parse(summary, now: Date()), isUnified: false) }
        var snapshot = ProviderSnapshot(plan: summary.membershipType.map { $0.dropFirst(Summary.unifiedPrefix.count).uppercased() }, fetchedAt: Date())
        // 合并后 usage-summary 里的按量付费一直是 0，要另外查。
        do {
            snapshot.balances = try parseExtra(try await get("dashboard/v2/usage-status?scope=user"))
        } catch {
            snapshot.notes.append(LocalizedMessage("provider.grokbot.extraUnreadable", ["reason": LocalizedMessage(error)]))
        }
        return Reading(snapshot: snapshot, isUnified: true)
    }

    struct ExtraUsage: Decodable {
        struct Month: Decodable { let usedCents: Double; let limitCents: Double?; let additionalUsageOff: Bool? }
        let availability: String?
        let monthlyUsage: Month?
    }

    /// 超出每周额度、从预付余额里扣的部分。没开通时没有这一项。
    func parseExtra(_ data: Data) throws -> [Balance] {
        let status = try QuotaJSON.decode(ExtraUsage.self, from: data, what: LocalizedMessage("provider.payload.monthly", ["provider": "Grok Build"]))
        guard status.availability == "available", let month = status.monthlyUsage, month.additionalUsageOff != true, month.limitCents != 0 else { return [] }
        return [Self.onDemand(used: month.usedCents, limit: month.limitCents)]
    }

    private static func onDemand(used: Double, limit: Double?) -> Balance {
        Balance(label: LocalizedMessage("provider.grokbot.onDemandUsed"), value: .verbatim(MoneyFormat.amount(Decimal(used) / 100, currency: "USD")),
                detail: limit.map { LocalizedMessage("provider.grokbot.onDemandLimit", ["amount": MoneyFormat.amount(Decimal($0) / 100, currency: "USD")]) })
    }

    // MARK: 令牌

    private func loadToken() async throws -> (String, String) {
        if let raw = try LocalCredentials.readFile(Self.grokBotSecrets) {
            let sealed = try Self.grokBotSealedToken(raw)
            return (try await unseal(sealed, service: "Grok Bot Safe Storage", app: "Grok Bot"), "Grok Bot")
        }
        if var value = try LocalCredentials.sqliteText(path: Self.cursorDatabase,
                                                       query: "SELECT value FROM ItemTable WHERE key = ?",
                                                       binding: "cursorAuth/accessToken") {
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\" \n"))
            guard !value.isEmpty else {
                throw ProviderError.authExpired(LocalizedMessage("provider.grokbot.signedOut", ["app": Self.grokBuild]))
            }
            if value.hasPrefix(Self.sealedPrefix) {
                value = try await unsealCursor(String(value.dropFirst(Self.sealedPrefix.count)))
            }
            return (value, Self.grokBuild)
        }
        throw ProviderError.notConfigured(LocalizedMessage("provider.grokbot.notFound"))
    }

    /// sand-secrets.json：`cursor-accounts` 是一段 JSON 字符串，
    /// `{"active": <id>, "accounts": {<id>: {"cursor-access-token": <base64 的 v10 密文>, ...}}}`。
    static func grokBotSealedToken(_ raw: Data) throws -> String {
        struct File: Decodable { let accountsJSON: String?
            enum CodingKeys: String, CodingKey { case accountsJSON = "cursor-accounts" } }
        struct Accounts: Decodable {
            struct Account: Decodable { let token: String?
                enum CodingKeys: String, CodingKey { case token = "cursor-access-token" } }
            let active: String?
            let accounts: [String: Account]?
        }
        let file = try QuotaJSON.decode(File.self, from: raw, what: .verbatim("Grok Bot sand-secrets.json"))
        guard let json = file.accountsJSON else {
            throw ProviderError.authExpired(LocalizedMessage("provider.grokbot.signedOut", ["app": "Grok Bot"]))
        }
        let accounts = try QuotaJSON.decode(Accounts.self, from: Data(json.utf8), what: LocalizedMessage("provider.payload.accounts", ["provider": "Grok Bot"]))
        guard let active = accounts.active, let token = accounts.accounts?[active]?.token, !token.isEmpty else {
            throw ProviderError.authExpired(LocalizedMessage("provider.grokbot.signedOut", ["app": "Grok Bot"]))
        }
        return token
    }

    /// Electron safeStorage：钥匙串密码 → PBKDF2-SHA1（salt "saltysalt"，1003 轮）→ AES-128-CBC，IV 为 16 个空格，密文以 "v10" 开头。
    private func unseal(_ base64: String, service: String, app: String) async throws -> String {
        let sealed = try Self.sealedData(base64, app: app)
        guard let password = try await LocalCredentials.keychainPassword(service: service) else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.grokbot.noKeychainItem", ["item": service]))
        }
        return try Self.decrypt(sealed, password: password, app: app)
    }

    /// 升级过的电脑上，同一个名字下可能有新旧两个钥匙串条目，钥匙不同：先试新的，没有或者解不开再试旧的（做法同 CodexBar）。
    private func unsealCursor(_ base64: String) async throws -> String {
        let service = "Cursor Safe Storage"
        let sealed = try Self.sealedData(base64, app: Self.grokBuild)
        var failure: any Error = ProviderError.notConfigured(LocalizedMessage("provider.grokbot.noKeychainItem", ["item": service]))
        for account in ["Cursor Key", "Cursor"] {
            guard let password = try await LocalCredentials.keychainPassword(service: service, account: account) else { continue }
            do { return try Self.decrypt(sealed, password: password, app: Self.grokBuild) } catch { failure = error }
        }
        throw failure
    }

    private static func sealedData(_ base64: String, app: String) throws -> Data {
        guard let sealed = Data(base64Encoded: base64), sealed.starts(with: Data("v10".utf8)) else {
            throw ProviderError.responseChanged(LocalizedMessage("provider.grokbot.unknownTokenFormat", ["app": app]))
        }
        return sealed
    }

    static func decrypt(_ sealed: Data, password: String, app: String) throws -> String {
        var key = Data(count: kCCKeySizeAES128)
        let salt = Data("saltysalt".utf8)
        let derive = key.withUnsafeMutableBytes { keyBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                                     saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                     keyBytes.bindMemory(to: UInt8.self).baseAddress, kCCKeySizeAES128)
            }
        }
        guard derive == kCCSuccess else { throw ProviderError.responseChanged(LocalizedMessage("provider.grokbot.keyDerivationFailed")) }
        let cipher = sealed.dropFirst(3)
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        var plain = Data(count: cipher.count + kCCBlockSizeAES128)
        var moved = 0
        let plainCapacity = plain.count
        let status = plain.withUnsafeMutableBytes { out in
            cipher.withUnsafeBytes { input in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, kCCKeySizeAES128, v.baseAddress,
                                input.baseAddress, cipher.count, out.baseAddress, plainCapacity, &moved)
                    }
                }
            }
        }
        // 钥匙不对时 PKCS7 也有约 1/256 的概率“解密成功”，所以再确认结果是一串可打印字符。
        guard status == kCCSuccess,
              let text = String(data: plain.prefix(moved), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.unicodeScalars.allSatisfy({ (0x21...0x7e).contains($0.value) }) else {
            throw ProviderError.responseChanged(LocalizedMessage("provider.grokbot.decryptFailed", ["app": app]))
        }
        return text
    }

    // MARK: 返回结构

    struct Summary: Decodable {
        struct Plan: Decodable {
            let used: Double?
            let limit: Double?
            let totalPercentUsed: Double?
            let autoPercentUsed: Double?
            let apiPercentUsed: Double?
        }
        struct Money: Decodable { let enabled: Bool?; let used: Double?; let limit: Double? }
        struct Individual: Decodable { let plan: Plan?; let onDemand: Money?; let overall: Money? }
        let membershipType: String?
        let isUnlimited: Bool?
        let billingCycleStart: String?
        let billingCycleEnd: String?
        let individualUsage: Individual?

        static let unifiedPrefix = "unified_"
        var isUnified: Bool { membershipType?.lowercased().hasPrefix(Self.unifiedPrefix) == true }
    }

    func decodeSummary(_ data: Data) throws -> Summary {
        try QuotaJSON.decode(Summary.self, from: data, what: LocalizedMessage("provider.payload.monthly", ["provider": "Grok Build"]))
    }

    func parse(_ summary: Summary, now: Date) throws -> ProviderSnapshot {
        var snapshot = ProviderSnapshot(plan: summary.membershipType?.uppercased(), fetchedAt: now)
        let end = QuotaDates.iso(summary.billingCycleEnd)
        let start = QuotaDates.iso(summary.billingCycleStart)
        let duration: TimeInterval? = {
            guard let start, let end, end > start else { return nil }
            return end.timeIntervalSince(start)
        }()
        if let plan = summary.individualUsage?.plan {
            let total = plan.totalPercentUsed ?? {
                guard let used = plan.used, let limit = plan.limit, limit > 0 else { return nil }
                return used / limit * 100
            }()
            if let total {
                snapshot.windows.append(QuotaWindow(id: "monthly", label: LocalizedMessage("window.monthlyTotal"), usedPercent: total, resetsAt: end, duration: duration))
            }
            if let auto = plan.autoPercentUsed, auto >= 0 {
                snapshot.windows.append(QuotaWindow(id: "auto", label: .verbatim("Auto"), usedPercent: auto, resetsAt: end, duration: duration))
            }
            if let api = plan.apiPercentUsed, api >= 0 {
                snapshot.windows.append(QuotaWindow(id: "api", label: .verbatim("API"), usedPercent: api, resetsAt: end, duration: duration))
            }
        } else if let overall = summary.individualUsage?.overall, overall.enabled == true,
                  let used = overall.used, let limit = overall.limit, limit > 0 {
            // 企业席位没有 plan 块，overall 是以美分计的花费和上限。
            snapshot.windows.append(QuotaWindow(id: "monthly", label: LocalizedMessage("window.monthlySpend"), usedPercent: used / limit * 100, resetsAt: end, duration: duration))
        }
        if let od = summary.individualUsage?.onDemand, od.enabled == true, let used = od.used {
            snapshot.balances.append(Self.onDemand(used: used, limit: od.limit))
        }
        if snapshot.windows.isEmpty {
            if summary.isUnlimited == true { return snapshot } // 不限量套餐：只显示套餐，不画额度
            throw ProviderError.responseChanged(LocalizedMessage("provider.grokbot.noMonthlyQuota"))
        }
        return snapshot
    }
}
