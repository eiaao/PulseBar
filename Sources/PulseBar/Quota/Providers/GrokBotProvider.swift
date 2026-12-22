import CommonCrypto
import Foundation

/// Grok Bot 和 Cursor 用同一个 Cursor 账号，额度也从 Cursor 的接口查：
/// - Grok Bot 周额度：`POST api2.cursor.sh/aiserver.v1.DashboardService/GetSandUsageStatus`
/// - Cursor 月额度：`GET cursor.com/api/usage-summary`
/// 令牌只读：先找 Grok Bot 的 sand-secrets.json，再找 Cursor IDE 的 state.vscdb。两处都是 Electron safeStorage 加密。
struct GrokBotProvider: QuotaProvider {
    static let grokBotSecrets = "~/Library/Application Support/Grok Bot/sand-secrets.json"
    static let cursorDatabase = "~/Library/Application Support/Cursor/User/globalStorage/state.vscdb"
    private static let sealedPrefix = "cursor-safe-storage:v1:"

    let descriptor = ProviderDescriptor(
        id: "grokbot",
        name: "Grok Bot / Cursor",
        brandID: "cursor",
        kind: .subscription,
        summary: "Grok Bot 每周额度、Cursor 本月额度（同一个 Cursor 账号）",
        access: .localCredential(disclosures: [
            AccessDisclosure(kind: .file, title: "读取 ~/Library/Application Support/Grok Bot/sand-secrets.json",
                             detail: "只取其中当前账号的 cursor-access-token（加密保存），不读刷新令牌，不修改文件。"),
            AccessDisclosure(kind: .keychain, title: "读取钥匙串条目「Grok Bot Safe Storage」",
                             detail: "用来解密上面的令牌。系统会弹框请你允许。"),
            AccessDisclosure(kind: .database, title: "没装 Grok Bot 时：只读打开 Cursor 的 state.vscdb",
                             detail: "只查询 cursorAuth/accessToken 一项；加密时读取钥匙串「Cursor Safe Storage」解密。"),
            AccessDisclosure(kind: .network, title: "请求 api2.cursor.sh 和 cursor.com",
                             detail: "分别读取 Grok Bot 每周额度和 Cursor 本月额度。令牌过期时只提示你打开 Grok Bot，PulseBar 不刷新登录。"),
        ]),
        regions: [],
        options: [],
        toolCandidates: []
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let (token, app) = try await loadToken()
        let payload = LocalCredentials.jwtPayload(token)
        if let exp = payload?["exp"] as? Double, Date(timeIntervalSince1970: exp) <= context.now {
            throw ProviderError.authExpired("\(app) 的登录已过期：打开 \(app) 让它自动续期后再刷新")
        }
        async let weekly = Result { try await sandUsage(token: token, app: app, now: context.now) }
        async let monthly = Result { try await usageSummary(token: token, payload: payload, app: app, now: context.now) }
        let (w, m) = await (weekly, monthly)

        // 两个读数各自独立：一个失败只记备注，两个都失败才算失败。
        switch (w, m) {
        case (.failure(let error), .failure):
            throw error
        case (.success(var snapshot), .success(let month)):
            snapshot.windows += month.windows
            snapshot.balances += month.balances
            snapshot.plan = snapshot.plan ?? month.plan
            return snapshot
        case (.success(var snapshot), .failure(let error)):
            snapshot.notes.append("Cursor 本月额度没读到：\(error.localizedDescription)")
            return snapshot
        case (.failure(let error), .success(var snapshot)):
            snapshot.notes.append("Grok Bot 每周额度没读到：\(error.localizedDescription)")
            return snapshot
        }
    }

    // MARK: Grok Bot 每周额度

    struct SandUsage: Decodable {
        let usagePercent: Double?
        let nextResetTimestampUtc: String?
        let hasNonZeroIncludedLimit: Bool?
        let usesPooledEnterpriseAllowance: Bool?
        let grokPlanLabel: String?
    }

    private func sandUsage(token: String, app: String, now: Date) async throws -> ProviderSnapshot {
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
        let data = try HTTP.requireOK(result, authHint: "\(app) 的登录已失效：在 \(app) 里重新登录后再刷新")
        return try parseSand(data, now: now)
    }

    func parseSand(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let usage = try QuotaJSON.decode(SandUsage.self, from: data, what: "Grok Bot 每周额度")
        if usage.usesPooledEnterpriseAllowance == true {
            throw ProviderError.vendor("这个账号用的是企业共享额度，没有个人读数")
        }
        if usage.hasNonZeroIncludedLimit == false {
            throw ProviderError.vendor("这个账号没有 Grok Bot 套餐内额度")
        }
        guard let percent = usage.usagePercent, percent >= 0 else {
            throw ProviderError.responseChanged("Grok Bot 每周额度里没有 usagePercent")
        }
        let label = usage.grokPlanLabel?.trimmingCharacters(in: .whitespaces)
        var snapshot = ProviderSnapshot(plan: label?.isEmpty == false ? label!.uppercased() : nil, fetchedAt: now)
        snapshot.windows = [QuotaWindow(id: "grokbot-weekly", label: "Grok Bot 每周", usedPercent: min(percent, 100),
                                        resetsAt: Self.resetDate(usage.nextResetTimestampUtc), duration: 7 * 86400)]
        return snapshot
    }

    /// Connect-RPC 的时间可能是 ISO 字符串，也可能是毫秒数字的字符串。
    private static func resetDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        if let date = QuotaDates.iso(raw) { return date }
        guard let number = Double(raw) else { return nil }
        return number > 1e11 ? QuotaDates.epochMillis(number) : QuotaDates.epochSeconds(number)
    }

    // MARK: Cursor 本月额度

    private func usageSummary(token: String, payload: [String: Any]?, app: String, now: Date) async throws -> ProviderSnapshot {
        guard let sub = payload?["sub"] as? String,
              let userID = sub.split(separator: "|").last.map(String.init), !userID.isEmpty else {
            throw ProviderError.authExpired("\(app) 的登录令牌里没有用户 ID：在 \(app) 里重新登录")
        }
        let result = try await HTTP.get(URL(string: "https://cursor.com/api/usage-summary")!, headers: [
            "Cookie": "WorkosCursorSessionToken=\(userID)%3A%3A\(token)",
            "Accept": "application/json",
            "User-Agent": "PulseBar",
        ])
        let data = try HTTP.requireOK(result, authHint: "\(app) 的登录已失效：在 \(app) 里重新登录后再刷新")
        return try parse(data, now: now)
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
                throw ProviderError.authExpired("Cursor 当前没有登录：在 Cursor 里登录后再刷新")
            }
            if value.hasPrefix(Self.sealedPrefix) {
                value = try await unseal(String(value.dropFirst(Self.sealedPrefix.count)), service: "Cursor Safe Storage", app: "Cursor")
            }
            return (value, "Cursor")
        }
        throw ProviderError.notConfigured("没有找到 Grok Bot 或 Cursor 的登录信息：先安装并登录其中一个")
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
        let file = try QuotaJSON.decode(File.self, from: raw, what: "Grok Bot sand-secrets.json")
        guard let json = file.accountsJSON else {
            throw ProviderError.authExpired("Grok Bot 当前没有登录：在 Grok Bot 里登录后再刷新")
        }
        let accounts = try QuotaJSON.decode(Accounts.self, from: Data(json.utf8), what: "Grok Bot 账号列表")
        guard let active = accounts.active, let token = accounts.accounts?[active]?.token, !token.isEmpty else {
            throw ProviderError.authExpired("Grok Bot 当前没有登录：在 Grok Bot 里登录后再刷新")
        }
        return token
    }

    /// Electron safeStorage：钥匙串密码 → PBKDF2-SHA1（salt "saltysalt"，1003 轮）→ AES-128-CBC，IV 为 16 个空格，密文以 "v10" 开头。
    private func unseal(_ base64: String, service: String, app: String) async throws -> String {
        guard let sealed = Data(base64Encoded: base64), sealed.starts(with: Data("v10".utf8)) else {
            throw ProviderError.responseChanged("\(app) 加密令牌的格式不认识")
        }
        guard let password = try await LocalCredentials.keychainPassword(service: service) else {
            throw ProviderError.notConfigured("钥匙串里没有「\(service)」，无法解密令牌")
        }
        return try Self.decrypt(sealed, password: password, app: app)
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
        guard derive == kCCSuccess else { throw ProviderError.responseChanged("解密钥匙派生失败") }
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
            throw ProviderError.responseChanged("\(app) 令牌解密失败（钥匙串里的钥匙可能不对）")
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
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let summary = try QuotaJSON.decode(Summary.self, from: data, what: "Cursor 本月用量")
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
                snapshot.windows.append(QuotaWindow(id: "monthly", label: "本月总额", usedPercent: total, resetsAt: end, duration: duration))
            }
            if let auto = plan.autoPercentUsed, auto >= 0 {
                snapshot.windows.append(QuotaWindow(id: "auto", label: "Auto", usedPercent: auto, resetsAt: end, duration: duration))
            }
            if let api = plan.apiPercentUsed, api >= 0 {
                snapshot.windows.append(QuotaWindow(id: "api", label: "API", usedPercent: api, resetsAt: end, duration: duration))
            }
        } else if let overall = summary.individualUsage?.overall, overall.enabled == true,
                  let used = overall.used, let limit = overall.limit, limit > 0 {
            // 企业席位没有 plan 块，overall 是以美分计的花费和上限。
            snapshot.windows.append(QuotaWindow(id: "monthly", label: "本月花费", usedPercent: used / limit * 100, resetsAt: end, duration: duration))
        }
        if let od = summary.individualUsage?.onDemand, od.enabled == true, let used = od.used {
            let detail = od.limit.map { "上限 \(MoneyFormat.amount(Decimal($0) / 100, currency: "USD"))" }
            snapshot.balances.append(Balance(label: "按量付费已用", value: MoneyFormat.amount(Decimal(used) / 100, currency: "USD"), detail: detail))
        }
        if snapshot.windows.isEmpty {
            if summary.isUnlimited == true { return snapshot } // 不限量套餐：只显示套餐，不画额度
            throw ProviderError.responseChanged("Cursor 本月用量里没有额度")
        }
        return snapshot
    }
}
