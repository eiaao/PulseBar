import Foundation

/// GLM Coding Plan（智谱 bigmodel / Z.ai）：用户填 API key，请求 `/api/monitor/usage/quota/limit`。
struct GLMProvider: QuotaProvider {
    static let zaiHost = "api.z.ai"

    let descriptor = ProviderDescriptor(
        id: "glm",
        name: "GLM",
        brandID: "zai",
        kind: .subscription,
        summary: LocalizedMessage("provider.glm.summary"),
        access: .apiKey(fieldLabel: .verbatim("GLM Coding Plan API key"), placeholder: "xxxxxxxx.xxxxxxxx",
                        helpURL: URL(string: "https://open.bigmodel.cn/usercenter/apikeys")),
        regions: [
            RegionOption(id: "china", name: LocalizedMessage("provider.regionChina", ["host": "open.bigmodel.cn"]), host: "open.bigmodel.cn"),
            RegionOption(id: "international", name: LocalizedMessage("provider.regionInternational", ["host": GLMProvider.zaiHost]), host: GLMProvider.zaiHost),
        ],
        options: [],
        toolCandidates: [],
        keywords: ["Z.ai", "Zhipu", "智谱"] // i18n:allow
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("GLM")
        let region = descriptor.region(context.source.regionID)!, host = region.host
        let headers = ["Authorization": "Bearer \(key)", "Accept": "application/json", "Accept-Language": "en-US,en"]
        let result = try await HTTP.get(URL(string: "https://\(host)/api/monitor/usage/quota/limit")!, headers: headers)
        let data = try HTTP.requireOK(result, authHint: LocalizedMessage("provider.keyRejectedCheckRegion", ["provider": "GLM"]))
        var snapshot = try parse(data, now: Date())
        snapshot.accountKey = context.accountKey(key, site: region.id)
        // 重置卡接口只在国际站验证过；国内站是否有同样的接口未实测，不去猜。
        if host == Self.zaiHost {
            do {
                snapshot.resetCredits = try await resets(headers: headers, now: context.now)
                snapshot.resetsReadAt = Date()
            } catch let error as ProviderError {
                if let previous = context.previousSnapshot, previous.accountKey == snapshot.accountKey {
                    (snapshot.resetCredits, snapshot.resetsReadAt) = (previous.resetCredits, previous.resetsReadAt)
                }
                snapshot.notes.append(LocalizedMessage("provider.credit.unreadable", ["reason": error.message]))
            }
        }
        return snapshot
    }

    struct Response: Decodable {
        struct Limit: Decodable {
            let type: String?
            let unit: Int?
            let percentage: FlexNumber?
            let nextResetTime: FlexNumber?
        }
        struct Payload: Decodable { let limits: [Limit]?; let level: String? }
        let success: Bool?
        let msg: String?
        let data: Payload?
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let response = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.quota", ["provider": "GLM"]))
        guard response.success != false, let payload = response.data else {
            throw ProviderError.vendor(LocalizedMessage("error.vendorReply", [
                "provider": "GLM", "reason": response.msg.map(LocalizedMessage.verbatim) ?? LocalizedMessage("error.noReason"),
            ]))
        }
        var snapshot = ProviderSnapshot(plan: payload.level?.uppercased(), fetchedAt: now)
        for limit in payload.limits ?? [] {
            guard let percent = limit.percentage?.value else { continue }
            let reset = QuotaDates.epochMillis(limit.nextResetTime?.value)
            let used = min(max(percent, 0), 100)
            switch (limit.type, limit.unit) {
            case ("TIME_LIMIT", _):
                snapshot.windows.append(QuotaWindow(id: "mcp", label: .verbatim("MCP"), usedPercent: used, resetsAt: reset, duration: nil))
            case ("TOKENS_LIMIT", let unit), ("CREDIT_LIMIT", let unit):
                // unit：3 = 5 小时，6 = 每周，7 = 每月；没有 unit 的老返回按 5 小时算。其余保留但不给窗口长度。
                let (id, label, duration): (String, LocalizedMessage, TimeInterval?) = switch unit {
                case 3, nil: ("5h", LocalizedMessage("window.fiveHour"), 5 * 3600)
                case 6: ("weekly", LocalizedMessage("window.weekly"), 7 * 86400)
                case 7: ("monthly", LocalizedMessage("window.monthly"), nil)
                case let other?: ("unit\(other)", LocalizedMessage("window.unit", ["unit": other]), nil)
                }
                snapshot.windows.append(QuotaWindow(id: id, label: label, usedPercent: used, resetsAt: reset, duration: duration))
            default:
                continue
            }
        }
        if snapshot.windows.isEmpty {
            throw ProviderError.responseChanged(LocalizedMessage("provider.glm.unknownTypes"))
        }
        return snapshot
    }

    // MARK: 重置卡（仅国际站）

    private struct ResetResponse: Decodable {
        struct Record: Decodable { let available: Bool?; let expireTime: String? }
        struct Payload: Decodable { let fiveHourResets: [Record]?; let weekResets: [Record]? }
        let success: Bool?
        let data: Payload?
    }

    private func resets(headers: [String: String], now: Date) async throws -> [ResetCredit] {
        let url = URL(string: "https://\(Self.zaiHost)/api/biz/customer-package-reset/list?targetType=PERSONAL")!
        let data = try HTTP.requireOK(try await HTTP.get(url, headers: headers), authHint: LocalizedMessage("provider.glm.resetsRejected"))
        let response = try QuotaJSON.decode(ResetResponse.self, from: data, what: LocalizedMessage("provider.payload.resets", ["provider": "GLM"]))
        guard response.success != false, let payload = response.data else {
            throw ProviderError.vendor(LocalizedMessage("provider.glm.resetsFailed"))
        }
        func group(_ records: [ResetResponse.Record]?, label: LocalizedMessage, refills: LocalizedMessage) -> ResetCredit? {
            let expiries = (records ?? []).filter { $0.available == true }.compactMap { Self.expiry($0.expireTime) }.filter { $0 > now }
            guard !expiries.isEmpty else { return nil }
            return ResetCredit(label: label, count: expiries.count, expiresAt: expiries.min(), refills: refills)
        }
        return [
            group(payload.fiveHourResets, label: LocalizedMessage("provider.credit.fiveHourReset"), refills: LocalizedMessage("provider.credit.refillsFiveHour")),
            group(payload.weekResets, label: LocalizedMessage("provider.credit.weeklyReset"), refills: LocalizedMessage("provider.credit.refillsWeekly")),
        ].compactMap { $0 }
    }

    /// `yyyy-MM-dd HH:mm:ss`，北京时间。
    private static func expiry(_ text: String?) -> Date? {
        guard let text else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.date(from: text)
    }
}
