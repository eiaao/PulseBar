import Foundation
import Testing
@testable import PulseBar

/// 解析测试：样本按各厂商接口的已知返回格式手写。
/// 不发网络请求，不读本机凭证。
private let now = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15T08:00:00Z
private func json(_ s: String) -> Data { Data(s.utf8) }
private func window(_ s: ProviderSnapshot, _ id: String) -> QuotaWindow? { s.windows.first { $0.id == id } }

private extension LocalizedMessage {
    var zh: String { text(in: "zh-CN") }
}

@Suite struct ClaudeParsing {
    let p = ClaudeProvider()

    func decode(_ s: String) throws -> ClaudeProvider.UsageResponse {
        try QuotaJSON.decode(ClaudeProvider.UsageResponse.self, from: json(s), what: .verbatim("t"))
    }

    @Test func windowsAndModelScoped() throws {
        let usage = try decode("""
        {"five_hour":{"utilization":42.0,"resets_at":"2027-01-15T10:00:00.123456+00:00"},
         "seven_day":{"utilization":10,"resets_at":"2027-01-20T00:00:00Z"},
         "limits":[{"kind":"weekly_scoped","percent":71,"scope":{"model":{"display_name":"Fable 5"}}},
                   {"kind":"weekly_scoped","percent":5,"scope":{"model":{"display_name":"Fable 5.2"}}},
                   {"kind":"other","percent":99}]}
        """)
        let w = p.windows(from: usage)
        #expect(w.map(\.id) == ["5h", "weekly", "model:fable"])
        #expect(w[0].remainingPercent == 58)
        #expect(w[0].resetsAt == QuotaDates.iso("2027-01-15T10:00:00.123Z"))
        #expect(w[2].label.zh == "Fable 周")
        // 没给 resets_at 的模型周额度沿用每周的重置时间
        #expect(w[2].resetsAt == w[1].resetsAt)
    }

    /// `spend` 的金额是 {amount_minor, currency, exponent}。
    @Test func prefersSpendOverLegacyExtraUsage() throws {
        let usage = try decode("""
        {"five_hour":{"utilization":20,"resets_at":null},
         "spend":{"enabled":true,"used":{"amount_minor":125,"currency":"USD","exponent":2},
                  "limit":{"amount_minor":1000,"currency":"USD","exponent":2}},
         "extra_usage":{"is_enabled":true,"used_credits":541,"monthly_limit":2000,"decimal_places":2}}
        """)
        #expect(p.windows(from: usage).map(\.id) == ["5h"])
        let money = p.extraUsage(from: usage)
        #expect(money?.value.zh == "$1.25")
        #expect(money?.detail?.zh == "本月上限 $10.00")
    }

    @Test func fallsBackToExtraUsageWhenSpendNegative() throws {
        let usage = try decode("""
        {"spend":{"enabled":true,"used":{"amount_minor":-1,"currency":"USD","exponent":2}},
         "extra_usage":{"is_enabled":true,"used_credits":541,"monthly_limit":null,"decimal_places":2}}
        """)
        #expect(p.extraUsage(from: usage)?.value.zh == "$5.41")
        #expect(p.extraUsage(from: usage)?.detail?.zh == "本月不设上限")
    }

    @Test func ultraHasNoFiveHourWindow() throws {
        let w = p.windows(from: try decode(#"{"five_hour":null,"seven_day":{"utilization":3,"resets_at":null}}"#))
        #expect(w.map(\.id) == ["weekly"])
    }

    @Test func resetCreditsCountOnlyUsableGrants() throws {
        let usage = try decode("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"resets_left":2,"ends_at":"2027-01-25T00:00:00Z","starts_at":"2027-01-01T00:00:00Z"},
          {"resets_left":1,"ends_at":"2027-01-18T00:00:00Z"},
          {"resets_left":3,"paused":true},
          {"resets_left":1,"starts_at":"2027-02-01T00:00:00Z"},
          {"resets_left":1,"ends_at":"2027-01-01T00:00:00Z"},
          {"resets_left":1,"gives_back_weekly":true}
        ]}}
        """)
        let credits = p.resetCredits(from: usage.cedar_ember!, now: now)
        #expect(credits.count == 2)
        #expect(credits[0].label.zh == "Limit Reset")
        #expect(credits[0].count == 3)
        #expect(credits[0].expiresAt == QuotaDates.iso("2027-01-18T00:00:00Z"))
        #expect(credits[1].label.zh == "Fable Reset")
        #expect(credits[1].count == 1)
        #expect(credits[1].expiresAt == nil)
    }

    @Test func ineligibleMeansNoCredits() throws {
        let usage = try decode(#"{"cedar_ember":{"eligible":false,"ineligible_reason":"plan","grants":[{"resets_left":2}]}}"#)
        #expect(p.resetCredits(from: usage.cedar_ember!, now: now).isEmpty)
    }

    @Test func throttlesCedarEmberSeparatelyFromQuotaReads() throws {
        // 首次拉取必须查重置卡
        #expect(ClaudeProvider.shouldQueryResets(enabled: true, previous: nil, isManual: false, now: now))

        let initialUsage = try decode("""
        {"five_hour":{"utilization":25,"resets_at":"2027-01-15T10:00:00Z"},
         "cedar_ember":{"eligible":true,"grants":[{"resets_left":2,"ends_at":"2027-01-25T00:00:00Z"}]}}
        """)
        let first = try p.buildSnapshot(usage: initialUsage, plan: "MAX", withResets: true, queriedResets: true, previous: nil, now: now)
        #expect(first.resetCredits.first?.count == 2)
        #expect(first.resetsFetchedAt == now)

        // 5 分钟后自动刷新（裸 /api/oauth/usage，不带 cedar_ember）：额度更新，但沿用上次的重置卡缓存
        let fiveMinLater = now.addingTimeInterval(5 * 60)
        #expect(!ClaudeProvider.shouldQueryResets(enabled: true, previous: first, isManual: false, now: fiveMinLater))
        #expect(!ClaudeProvider.shouldQueryResets(enabled: true, previous: first, isManual: true, now: fiveMinLater))

        let plainUsage = try decode(#"{"five_hour":{"utilization":40,"resets_at":"2027-01-15T10:00:00Z"}}"#)
        let second = try p.buildSnapshot(usage: plainUsage, plan: "MAX", withResets: true, queriedResets: false, previous: first, now: fiveMinLater)
        #expect(second.windows.first?.usedPercent == 40)
        #expect(second.resetCredits == first.resetCredits)
        #expect(second.resetsFetchedAt == now)

        // 15 分钟后：手动刷新可再查重置卡，后台自动刷新仍不查（等满 60 分钟）
        let fifteenMinLater = now.addingTimeInterval(15 * 60)
        #expect(ClaudeProvider.shouldQueryResets(enabled: true, previous: second, isManual: true, now: fifteenMinLater))
        #expect(!ClaudeProvider.shouldQueryResets(enabled: true, previous: second, isManual: false, now: fifteenMinLater))

        let oneHourLater = now.addingTimeInterval(60 * 60)
        #expect(ClaudeProvider.shouldQueryResets(enabled: true, previous: second, isManual: false, now: oneHourLater))

        // 关闭“读取重置卡”时不请求、也不保留旧重置卡
        #expect(!ClaudeProvider.shouldQueryResets(enabled: false, previous: nil, isManual: true, now: oneHourLater))
        let disabled = try p.buildSnapshot(usage: plainUsage, plan: "MAX", withResets: false, queriedResets: false, previous: second, now: oneHourLater)
        #expect(disabled.resetCredits.isEmpty)
        #expect(disabled.resetsFetchedAt == nil)
    }
}

/// 用掉重置卡以后，卡数要跟着变。样本照 2026-12-24 那次：后台每 3 分钟读一次额度，上次查卡在 14 分钟前。
@Suite struct ClaudeResetCardUse {
    /// 按次序给出回复，并记下每次请求带没带重置卡参数。
    private actor Server {
        private var replies: [Result<(Int, String), ProviderError>]
        private(set) var askedResets: [Bool] = []
        init(_ replies: [Result<(Int, String), ProviderError>]) { self.replies = replies }

        func reply(_ withResets: Bool) throws -> HTTPResult {
            askedResets.append(withResets)
            let (status, body) = try replies.removeFirst().get()
            let headers = status == 429 ? ["Retry-After": "1200"] : [:]
            return HTTPResult(data: json(body), response: HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: status, httpVersion: nil, headerFields: headers)!)
        }
    }

    private static func usage(fiveHour: Int, weekly: Int, cards: Int? = nil) -> String {
        let cedar = cards.map { #","cedar_ember":{"eligible":true,"grants":[{"resets_left":\#($0),"ends_at":"2099-01-01T00:00:00Z"}]}"# } ?? ""
        return #"{"five_hour":{"utilization":\#(fiveHour),"resets_at":"2027-01-15T10:00:00Z"},"seven_day":{"utilization":\#(weekly),"resets_at":"2027-01-19T00:00:00Z"}\#(cedar)}"#
    }

    /// 用卡之前的最后一次读数：2 张卡，是 14 分钟前查到的。
    private func before() throws -> ProviderSnapshot {
        let p = ClaudeProvider()
        let read = try QuotaJSON.decode(ClaudeProvider.UsageResponse.self, from: json(Self.usage(fiveHour: 16, weekly: 76, cards: 2)), what: .verbatim("t"))
        var snapshot = try p.buildSnapshot(usage: read, plan: nil, withResets: true, queriedResets: true, previous: nil, now: now.addingTimeInterval(-14 * 60))
        snapshot.fetchedAt = now.addingTimeInterval(-3 * 60)
        return snapshot
    }

    private func refresh(_ server: Server, previous: ProviderSnapshot, at time: Date = now, isManual: Bool = false) async throws -> ProviderSnapshot {
        let root = FileManager.default.temporaryDirectory.appending(path: "pulsebar-claude-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try json(#"{"claudeAiOauth":{"accessToken":"test"}}"#).write(to: root.appending(path: ".credentials.json"))
        let source = QuotaSource(id: UUID(), providerID: "claude", options: [:], root: root.path, addedAt: now)
        return try await ClaudeProvider(request: { _, withResets in try await server.reply(withResets) })
            .fetch(ProviderContext(source: source, secret: nil, now: time, previousSnapshot: previous, isManual: isManual))
    }

    @Test func usingACardReadsTheCountAgainInTheSameRefresh() async throws {
        let server = Server([.success((200, Self.usage(fiveHour: 0, weekly: 0))), .success((200, Self.usage(fiveHour: 0, weekly: 0, cards: 1)))])
        let after = try await refresh(server, previous: before())
        #expect(after.resetCredits.map(\.count) == [1])
        #expect(after.notes.isEmpty)
        #expect(await server.askedResets == [false, true])

        // 查到以后回到每小时一次，不多发请求。
        let next = Server([.success((200, Self.usage(fiveHour: 1, weekly: 0)))])
        #expect(try await refresh(next, previous: after, at: Date().addingTimeInterval(180)).resetCredits.map(\.count) == [1])
        #expect(await next.askedResets == [false])
    }

    @Test func ordinaryRefreshAsksOnlyOnce() async throws {
        let server = Server([.success((200, Self.usage(fiveHour: 17, weekly: 76)))])
        #expect(try await refresh(server, previous: before()).resetCredits.map(\.count) == [2])
        // 5 小时窗口到点换了一轮，不是用卡。
        let rolled = Server([.success((200, #"{"five_hour":{"utilization":0,"resets_at":"2027-01-15T15:00:00Z"},"seven_day":{"utilization":76,"resets_at":"2027-01-19T00:00:00Z"}}"#))])
        #expect(try await refresh(rolled, previous: before()).resetCredits.map(\.count) == [2])
        #expect(await server.askedResets + rolled.askedResets == [false, false])
    }

    @Test func rateLimitedCountIsNotShownAndWaitsForTheServer() async throws {
        let server = Server([.success((200, Self.usage(fiveHour: 0, weekly: 0))), .success((429, ""))])
        let after = try await refresh(server, previous: before())
        // 额度照常更新；旧卡数不再显示，写明还没查到。
        #expect(window(after, "weekly")?.usedPercent == 0)
        #expect(after.resetCredits.isEmpty)
        #expect(after.notes.map(\.key) == ["provider.claude.resetsPending"])

        // 服务端说 20 分钟后再来：没到时间，手动刷新也不查卡。
        let waiting = Server([.success((200, Self.usage(fiveHour: 1, weekly: 0)))])
        let still = try await refresh(waiting, previous: after, at: Date().addingTimeInterval(19 * 60), isManual: true)
        #expect(await waiting.askedResets == [false])
        #expect(still.notes.map(\.key) == ["provider.claude.resetsPending"])

        let ready = Server([.success((200, Self.usage(fiveHour: 1, weekly: 0))), .success((200, Self.usage(fiveHour: 1, weekly: 0, cards: 1)))])
        let done = try await refresh(ready, previous: still, at: Date().addingTimeInterval(21 * 60))
        #expect(done.resetCredits.map(\.count) == [1])
        #expect(done.notes.isEmpty)
    }

    @Test func failedCountIsReadAgainOnTheNextRefresh() async throws {
        let server = Server([.success((200, Self.usage(fiveHour: 0, weekly: 0))), .failure(.network(.verbatim("t")))])
        let after = try await refresh(server, previous: before())
        #expect(after.resetCredits.isEmpty)

        let next = Server([.success((200, Self.usage(fiveHour: 0, weekly: 0))), .success((200, Self.usage(fiveHour: 0, weekly: 0, cards: 1)))])
        #expect(try await refresh(next, previous: after, at: Date()).resetCredits.map(\.count) == [1])
    }

    /// 服务端拒绝重置卡参数时不反复查，回到每小时一次。
    @Test func rejectedCountFallsBackToHourly() async throws {
        let server = Server([.success((200, Self.usage(fiveHour: 0, weekly: 0))), .success((400, ""))])
        let after = try await refresh(server, previous: before())
        #expect(after.resetCredits.isEmpty)
        #expect(after.notes.map(\.key) == ["provider.claude.resetsRejected"])
        let next = Server([.success((200, Self.usage(fiveHour: 0, weekly: 0)))])
        _ = try await refresh(next, previous: after, at: Date().addingTimeInterval(180))
        #expect(await next.askedResets == [false])
    }
}

@Suite struct CodexParsing {
    let p = CodexProvider()

    @Test func namesWindowsByLengthIncludingSpark() throws {
        let usage = try QuotaJSON.decode(CodexProvider.UsageResponse.self, from: json("""
        {"plan_type":"pro",
         "rate_limit":{"primary_window":{"used_percent":20,"limit_window_seconds":604800,"reset_at":1800086400},
                       "secondary_window":null},
         "additional_rate_limits":[{"limit_name":"codex_spark","rate_limit":{"primary_window":{"used_percent":"55","reset_after_seconds":3600}}}],
         "rate_limit_reset_credits":{"available_count":2}}
        """), what: .verbatim("t"))
        let w = p.windows(from: usage, now: now)
        #expect(w.map(\.label.zh) == ["每周", "Spark 5 小时"])
        #expect(w[0].resetsAt == Date(timeIntervalSince1970: 1_800_086_400))
        #expect(w[1].usedPercent == 55)
        #expect(w[1].resetsAt == now.addingTimeInterval(3600))
        #expect(usage.rate_limit_reset_credits?.available_count?.value == 2)
    }
}

@Suite struct AntigravityParsing {
    let p = AntigravityProvider()

    @Test func takesLastJSONLineAndKnownBuckets() throws {
        let out = """
        Checking for updates…
        {"status":"OK","command":{"data":{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.25,"resetTime":"2027-01-15T12:00:00Z"},{"bucketId":"gemini-weekly","remainingFraction":0.9,"resetTime":"1970-01-01T00:00:00Z"},{"bucketId":"3p-5h","disabled":true,"remainingFraction":0.1},{"bucketId":"3p-weekly"},{"bucketId":"unknown","remainingFraction":0.5}]}]}}}
        """
        let s = try p.parse(out, now: now)
        #expect(s.windows.map(\.id) == ["gemini-5h", "gemini-weekly"])
        #expect(window(s, "gemini-5h")?.remainingPercent == 25)
        // epoch 0 当作“没有重置时间”
        #expect(window(s, "gemini-weekly")?.resetsAt == nil)
    }

    /// 用一个假的 agy 走完整个查询：账号来自这次运行的日志，日志读完就删；旧版没有 --log-file 时额度照常。
    @Test(arguments: [true, false]) func accountComesFromThisRunsLog(supportsLogFile: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pb-agy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent("agy"), seen = dir.appendingPathComponent("seen")
        try """
        #!/bin/sh
        if [ "$1" = "--log-file" ]; then
          \(supportsLogFile ? "" : "echo 'flags provided but not defined: -log-file' >&2; exit 2")
          echo "$2" > '\(seen.path)'
          echo 'I1223 08:28:17.720365 1 server_oauth.go:408] OAuth: authenticated successfully as someone@example.com' > "$2"
        fi
        echo '{"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.75}]}]}}}'
        """.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        var source = QuotaSource(id: UUID(), providerID: "antigravity", options: [:], addedAt: now)
        source.toolPath = tool.path
        let s = try await p.fetch(ProviderContext(source: source, secret: nil, now: now))
        #expect(s.windows.map(\.usedPercent) == [25])
        #expect(s.account == (supportsLogFile ? "someone@example.com" : nil))
        if supportsLogFile {
            let log = try String(contentsOf: seen, encoding: .utf8).trimmingCharacters(in: .newlines)
            #expect(!FileManager.default.fileExists(atPath: log))
        }
    }

    @Test func loginErrorIsAuth() {
        #expect {
            try p.parse(#"{"status":"ERROR","error":"You are not signed in"}"#, now: now)
        } throws: { error in
            if case ProviderError.authExpired = error { return true }
            return false
        }
    }
}

@Suite struct GrokBotParsing {
    let p = GrokBotProvider()

    @Test func sandWeeklyUsage() throws {
        let s = try p.parseSand(json(#"{"usagePercent":62.5,"nextResetTimestampUtc":"2027-01-19T00:00:00Z","hasNonZeroIncludedLimit":true,"grokPlanLabel":"SuperGrok"}"#), now: now).snapshot
        #expect(s.plan == "SUPERGROK")
        #expect(s.windows.first?.label.zh == "Grok Bot 每周")
        #expect(s.windows.first?.remainingPercent == 37.5)
        #expect(s.windows.first?.resetsAt == QuotaDates.iso("2027-01-19T00:00:00Z"))
    }

    @Test func sandResetAsMillisString() throws {
        let s = try p.parseSand(json(#"{"usagePercent":10,"nextResetTimestampUtc":"1800086400000"}"#), now: now).snapshot
        #expect(s.windows.first?.resetsAt == Date(timeIntervalSince1970: 1_800_086_400))
    }

    @Test(arguments: [#"{"usesPooledEnterpriseAllowance":true,"usagePercent":5}"#, #"{"hasNonZeroIncludedLimit":false}"#, #"{}"#])
    func sandWithoutPersonalReadingThrows(body: String) {
        #expect(throws: ProviderError.self) { try p.parseSand(json(body), now: now) }
    }

    @Test func picksActiveAccountToken() throws {
        let accounts = #"{"active":"b","accounts":{"a":{"cursor-access-token":"AAA"},"b":{"cursor-access-token":"BBB","cursor-refresh-token":"R"}}}"#
        let file = try JSONSerialization.data(withJSONObject: ["version": 1, "cursor-accounts": accounts])
        #expect(try GrokBotProvider.grokBotSealedToken(file) == "BBB")
    }

    @Test func signedOutIsAuthError() throws {
        let file = try JSONSerialization.data(withJSONObject: ["version": 1, "cursor-accounts": #"{"accounts":{}}"#])
        #expect { try GrokBotProvider.grokBotSealedToken(file) } throws: { error in
            if case ProviderError.authExpired = error { return true }
            return false
        }
    }

    /// 测试向量用 Python hashlib + openssl 按 Electron safeStorage 的规则生成（密码 test-password）。
    @Test func decryptsElectronSafeStorage() throws {
        let sealed = Data(base64Encoded: "djEwsZ4sxFwtHRRXROZDGKqTLx5c+9PTNWSiBfCYxcL3Thso5GQXL+XWHJUdXKo1akCd5zrrEzhoY85W79sxgPKMoCKMjqPcpweJJ+1KlZWZEVo=")!
        let token = try GrokBotProvider.decrypt(sealed, password: "test-password", app: "t")
        #expect(token == "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhdXRoMHx1c2VyXzEyMyJ9.c2lnbmF0dXJl")
        #expect(LocalCredentials.jwtPayload(token)?["sub"] as? String == "auth0|user_123")
        #expect(throws: ProviderError.self) { try GrokBotProvider.decrypt(sealed, password: "wrong", app: "t") }
    }

    @Test func planPercentsAndOnDemand() throws {
        let s = try p.parse(p.decodeSummary(json("""
        {"membershipType":"pro","billingCycleStart":"2027-01-01T00:00:00.000Z","billingCycleEnd":"2027-02-01T00:00:00.000Z",
         "individualUsage":{"plan":{"totalPercentUsed":37.5,"autoPercentUsed":12,"apiPercentUsed":-1},
                            "onDemand":{"enabled":true,"used":1234,"limit":5000}}}
        """)), now: now)
        #expect(s.plan == "PRO")
        #expect(s.windows.map(\.id) == ["monthly", "auto"])
        #expect(window(s, "monthly")?.duration == TimeInterval(31 * 86400), "\(String(describing: window(s, "monthly")?.duration))")
        #expect(s.balances.first?.value.zh == "$12.34")
    }

    @Test func enterpriseOverallInCents() throws {
        let s = try p.parse(p.decodeSummary(json(#"{"individualUsage":{"overall":{"enabled":true,"used":2500,"limit":10000}}}"#)), now: now)
        #expect(window(s, "monthly")?.usedPercent == 25)
    }

    @Test func unlimitedWithoutWindowsIsNotAnError() throws {
        let s = try p.parse(p.decodeSummary(json(#"{"membershipType":"ultra","isUnlimited":true,"individualUsage":{}}"#)), now: now)
        #expect(s.windows.isEmpty)
    }

    /// 合并进 The X Subscription 的账号只有一个每周额度。返回内容照 CodexBar 测试里 2026-10-19 脱敏后的真实返回。
    @Test func unifiedAccountHasOneWeeklyPool() throws {
        let week = try p.parseSand(json(#"{"isUnified":true,"usagePercent":70,"hasNonZeroIncludedLimit":true,"nextResetTimestampUtc":"2027-01-19T00:00:00Z"}"#), now: now)
        let summary = try p.decodeSummary(json("""
        {"membershipType":"unified_ultra","limitType":"user","billingCycleStart":"2026-10-01T00:00:00.000Z","billingCycleEnd":"2026-11-01T00:00:00.000Z",
         "individualUsage":{"onDemand":{"enabled":true,"used":0,"limit":1000,"remaining":1000}}}
        """))
        #expect(week.isUnified && summary.isUnified)
        let extra = try p.parseExtra(json("""
        {"availability":"available","monthlyUsage":{"usedCents":93,"limitCents":1000,"creditsUsedCents":0,
         "periodStart":"2026-10-01T00:00:00.000Z","resetsAt":"2026-11-01T00:00:00.000Z"}}
        """))
        #expect(extra.map(\.value.zh) == ["$0.93"] && extra.first?.detail?.zh == "上限 $10.00")
        #expect(try p.parseExtra(json(#"{"availability":"identity_unlinked"}"#)).isEmpty)

        // 月度接口里剩下的旧数字不显示
        var stale = ProviderSnapshot(plan: "ULTRA", fetchedAt: now)
        stale.windows = [QuotaWindow(id: "monthly", label: LocalizedMessage("window.monthlyTotal"), usedPercent: 100, resetsAt: nil, duration: nil)]
        stale.balances = extra
        let month = GrokBotProvider.Reading(snapshot: stale, isUnified: false)
        let shown = try p.combine(.success(week), .success(month))
        #expect(shown.windows.map(\.label.key) == ["window.weekly"] && shown.balances == extra)
        // 每周额度没读到，就是没有额度可看，不能显示成空的卡片
        let failed: Result<GrokBotProvider.Reading, any Error> = .failure(ProviderError.vendor(.verbatim("x")))
        #expect(throws: ProviderError.self) { try p.combine(failed, .success(.init(snapshot: stale, isUnified: true))) }
        #expect(try p.combine(failed, .success(month)).windows.map(\.id) == ["monthly"])
    }
}

@Suite struct KimiParsing {
    let p = KimiProvider()

    @Test func stringNumbersAndWeeklyPlan() throws {
        let s = try p.parse(json("""
        {"usage":{"limit":"2048","used":"512","resetTime":"2027-01-20T00:00:00Z"},
         "limits":[{"window":{"duration":"300","timeUnit":"TIME_UNIT_MINUTE"},
                    "detail":{"limit":"100","remaining":"30","resetTime":"2027-01-15T10:00:00Z"}},
                   {"window":{"duration":"5","timeUnit":"TIME_UNIT_HOUR"},"detail":{"limit":"0","used":"0"}}]}
        """), now: now)
        #expect(s.plan == "Moderato")
        #expect(s.windows.count == 2)
        #expect(s.windows[0].label.zh == "5 小时")
        #expect(s.windows[0].usedPercent == 70)
        #expect(window(s, "plan")?.label.zh == "每周")
        #expect(window(s, "plan")?.usedPercent == 25)
    }

    @Test func unknownPlanHasNoMadeUpDuration() throws {
        let s = try p.parse(json(#"{"usage":{"limit":"999","used":"1"}}"#), now: now)
        #expect(window(s, "plan")?.label.zh == "套餐额度")
        #expect(window(s, "plan")?.duration == nil)
    }
}

@Suite struct GLMParsing {
    let p = GLMProvider()

    @Test func mapsUnitsToWindows() throws {
        let s = try p.parse(json("""
        {"success":true,"data":{"level":"pro","limits":[
          {"type":"TIME_LIMIT","percentage":12,"nextResetTime":1800003600000},
          {"type":"TOKENS_LIMIT","unit":3,"percentage":"64"},
          {"type":"TOKENS_LIMIT","unit":6,"percentage":20},
          {"type":"CREDIT_LIMIT","unit":7,"percentage":140},
          {"type":"OTHER","percentage":1}
        ]}}
        """), now: now)
        #expect(s.plan == "PRO")
        #expect(s.windows.map(\.id) == ["mcp", "5h", "weekly", "monthly"])
        #expect(window(s, "mcp")?.resetsAt == Date(timeIntervalSince1970: 1_800_003_600))
        #expect(window(s, "monthly")?.usedPercent == 100) // 超过 100 截到 100
    }

    @Test func vendorFailure() {
        #expect(throws: ProviderError.self) {
            try p.parse(json(#"{"success":false,"msg":"token expired"}"#), now: now)
        }
    }
}

@Suite struct MiniMaxParsing {
    let p = MiniMaxProvider()

    @Test func percentAndLegacyRemainingCounts() throws {
        let s = try p.parse(json("""
        {"base_resp":{"status_code":0},"model_remains":[
          {"model_name":"MiniMax-M3","current_interval_remaining_percent":80,"current_weekly_remaining_percent":"40",
           "start_time":1799990000000,"end_time":1800008000000},
          {"model_name":"Legacy","current_interval_total_count":200,"current_interval_usage_count":150}
        ]}
        """), now: now)
        #expect(window(s, "MiniMax-M3-5h")?.remainingPercent == 80)
        #expect(window(s, "MiniMax-M3-5h")?.duration == 18000)
        #expect(window(s, "MiniMax-M3-weekly")?.remainingPercent == 40)
        // usage_count 实际是剩余次数：剩 150/200 → 用了 25%
        #expect(window(s, "Legacy-5h")?.usedPercent == 25)
    }

    @Test func nonZeroStatusIsVendorError() {
        #expect(throws: ProviderError.self) {
            try p.parse(json(#"{"base_resp":{"status_code":1004,"status_msg":"invalid key"}}"#), now: now)
        }
    }
}

@Suite struct DeepSeekParsing {
    let p = DeepSeekProvider()

    @Test func picksFirstCurrencyWithMoney() throws {
        let s = try p.parse(json("""
        {"is_available":true,"balance_infos":[
          {"currency":"CNY","total_balance":"0.00","granted_balance":"0.00","topped_up_balance":"0.00"},
          {"currency":"USD","total_balance":"12.50","granted_balance":"2.50","topped_up_balance":"10.00"}
        ]}
        """), now: now)
        #expect(s.balances.first?.value.zh == "$12.50")
        #expect(s.notes.isEmpty)
    }

    @Test func unavailableAddsNote() throws {
        let s = try p.parse(json(#"{"is_available":false,"balance_infos":[{"currency":"CNY","total_balance":"0"}]}"#), now: now)
        #expect(s.balances.first?.value.zh == "¥0.00")
        #expect(!s.notes.isEmpty)
    }
}

/// 样例逐字取自 https://opencode.ai/docs/console/go/ 的 Usage 一节。
@Suite struct OpenCodeGoParsing {
    @Test func officialSample() throws {
        let s = try OpenCodeGoProvider().parse(json("""
        {
          "usage": {
            "rolling": { "status": "ok", "percent": 30, "resetsAt": "2026-11-21T15:00:00.000Z" },
            "weekly": { "status": "rate-limited", "percent": 100, "resetsAt": "2026-11-23T00:00:00.000Z" },
            "monthly": { "status": "ok", "percent": 50, "resetsAt": "2026-12-01T00:00:00.000Z" }
          }
        }
        """), now: now)
        #expect(s.windows.map(\.id) == ["5h", "weekly", "monthly"])
        #expect(s.windows.map(\.remainingPercent) == [70, 0, 50])
        #expect(s.windows.map(\.resetsAt) == ["2026-11-21T15:00:00Z", "2026-11-23T00:00:00Z", "2026-12-01T00:00:00Z"].map(QuotaDates.iso))
        #expect(s.windows[0].isFiveHour && s.windows[1].isWeekly) // 接上 5 小时和周额度的提醒
    }

    /// key 有效但没有订阅，不能说成 key 失效。
    @Test func noSubscriptionShowsTheReason() throws {
        let error = try OpenCodeGoProvider().notCovered(json(#"{ "type": "error", "error": { "type": "EntitlementError", "message": "OpenCode Go subscription required." } }"#))
        #expect(error.kind == .other)
        #expect(error.message.zh.contains("OpenCode Go subscription required."))
    }
}

/// 样例逐字取自 https://openrouter.ai/docs/api/api-reference 的 credits 和 api-keys/get-current-key；后者去掉了不读的字段。
@Suite struct OpenRouterParsing {
    let p = OpenRouterProvider()

    @Test func balanceIsCreditsMinusUsage() throws {
        let s = try p.parseCredits(json(#"{"data":{"total_credits":100.5,"total_usage":25.75}}"#), now: now)
        #expect(s.balances.map(\.value.zh) == ["$74.75"])
        #expect(s.balanceAmounts == [BalanceAmount(currency: "USD", kind: .toppedUp, value: 74.75)])
    }

    /// 赠送的额度是另一池，不能加进账户余额。数值取自字段说明里的示例。
    @Test func grantsAreSeparate() throws {
        let s = try p.parseCredits(json(#"{"data":{"total_credits":100.5,"total_usage":25.75,"grant_credits":250,"grant_usage":102.43}}"#), now: now)
        #expect(s.balances.map(\.value.zh) == ["$74.75", "$147.57"])
    }

    /// 普通 key 只读得到自己的限额：要写明是 key 限额，也不能当成余额记每日花费。
    @Test func keyLimitIsNotTheBalance() throws {
        let s = try p.parseKey(json(#"{"data":{"label":"sk-or-v1-au7...890","limit":100,"limit_remaining":74.5,"limit_reset":"monthly","usage":25.5}}"#), now: now)
        let limit = try #require(s.balances.first)
        #expect(limit.value.zh == "$74.50")
        #expect(limit.label.zh.contains("key 限额") && limit.detail?.zh.contains("不是账户余额") == true)
        #expect(s.balanceAmounts == nil && !s.notes.isEmpty)

        let unlimited = try p.parseKey(json(#"{"data":{"limit":null,"limit_remaining":null,"limit_reset":null,"usage":25.5}}"#), now: now)
        #expect(unlimited.balances.first?.value.zh == "不限额")
    }
}

@Suite struct MiMoParsing {
    let p = MiMoProvider()

    /// 样例逐字取自 https://mimo.mi.com/docs/en-US/api/asset/credits-get ；时间是 UTC。
    @Test func officialPlanSample() throws {
        let s = try p.parsePlan(json("""
        {"object":"token_plan","plan_code":"pro","period":{"start_at":"2026-09-21 23:59:59","end_at":"2027-09-21 23:59:59"},
         "quota":{"total_credits":10000000,"used_credits":1500000,"remaining_credits":8500000},"auto_renew":false,"claw_enabled":false}
        """), now: now)
        let plan = try #require(s.windows.first)
        #expect(plan.remainingPercent == 85)
        #expect(plan.measured == true)
        #expect(s.quotaBalances?.first?.value == 8_500_000 && s.quotaBalances?.first?.resetsAt == plan.resetsAt)
        #expect(plan.resetsAt == QuotaDates.iso("2027-09-21T23:59:59Z"))
        #expect(plan.duration == TimeInterval(365 * 86400))
        #expect(s.plan == "Pro" && !s.notes.isEmpty)
    }

    private func wallet(cash: Double = 0, gift: Double = 0, frozen: Double = 0, credit: Double = 0, isAvailable: Bool = true) throws -> ProviderSnapshot {
        try p.parseBalance(json("""
        {"object":"balance","is_available":\(isAvailable),"balance_infos":[{"currency":"CNY","cash_balance":"\(cash)","gift_balance":"\(gift)","frozen_balance":"\(frozen)",
         "credit_limit":"500.00","credit_available":"\(credit)","total_available":"\(cash + gift + credit)"}]}
        """), now: now)
    }

    /// 官方的总额加回了冻结部分，能用的要减掉它。
    @Test func frozenMoneyIsNotAvailable() throws {
        #expect(try wallet(cash: 100, frozen: 40).quotaBalances?.first?.value == 60)
        #expect(try wallet(cash: 100, frozen: 40).balances.map(\.value.zh) == ["¥60.00"])
        #expect(try wallet(cash: 100, frozen: 100, isAvailable: false).balances.map(\.value.zh) == ["¥0.00"])
    }

    /// 只花授信额度也是花钱。
    @Test func spendingCreditCounts() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), id = UUID(), later = now.addingTimeInterval(120)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = QuotaHistoryStore(databaseURL: dir.appending(path: "quota-history.sqlite"))
        try await store.record(sourceID: id, providerID: "mimo", snapshot: wallet(credit: 380), at: now)
        try await store.record(sourceID: id, providerID: "mimo", snapshot: wallet(credit: 370), at: later)
        let money = QuotaTrendData(samples: try await store.samples(id, now: later), now: later, calendar: .current, usageAsOf: nil).money
        let trend = try #require(money.first?.trend)
        #expect(trend.latest == 370 && trend.days.last?.amount == 10)
    }

    /// 这一份按字段表手写：总可用 = 现金 + 赠送 + 可用授信。
    @Test func payAsYouGoShowsAsBalance() throws {
        let s = try p.parseBalance(json("""
        {"object":"balance","is_available":true,"balance_infos":[{"currency":"CNY","cash_balance":"30.00","gift_balance":"5.50","frozen_balance":"0.00",
         "credit_limit":"100.00","credit_available":"60.00","total_available":"95.50"}]}
        """), now: now)
        #expect(s.balances.map(\.value.zh) == ["¥95.50"])
        #expect(s.notes.map(\.zh).contains { $0.contains("¥60.00") })
        #expect(s.balanceAmounts?.map(\.value) == [90, 5.5])
        let source = QuotaSource(id: UUID(), providerID: "mimo", options: [:], addedAt: now)
        #expect(QuotaStore.Entry(source: source, provider: p, state: .init(snapshot: s), effectiveRefreshMinutes: 2).kind == .balance)
    }
}

/// 两份样例逐字取自 https://docs.ollama.com/api/balance 。
@Suite struct OllamaCloudParsing {
    let p = OllamaCloudProvider()

    @Test func includedCreditsSample() throws {
        let s = try p.parse(json("""
        {
          "included": {
            "balance_usd": 72.5,
            "allowance_usd": 100,
            "period": {
              "from": "2026-09-15T09:30:00Z",
              "until": "2026-10-15T09:30:00Z"
            }
          },
          "purchased": {
            "balance_usd": 25
          }
        }
        """), now: now)
        let month = try #require(s.windows.first)
        #expect(s.windows.count == 1 && abs(month.remainingPercent - 72.5) < 1e-9)
        #expect(month.resetsAt == QuotaDates.iso("2026-10-15T09:30:00Z") && month.duration == TimeInterval(30 * 86400))
        #expect(s.balances.map(\.value.zh) == ["$72.50", "$25.00"])
    }

    @Test func legacyPlanSample() throws {
        let s = try p.parse(json("""
        {
          "included": {
            "session": {
              "remaining_percent": 75,
              "resets_at": "2026-10-01T07:00:00Z"
            },
            "weekly": {
              "remaining_percent": 40,
              "resets_at": "2026-10-05T00:00:00Z"
            }
          },
          "purchased": {
            "balance_usd": 25
          }
        }
        """), now: now)
        #expect(s.windows.map(\.remainingPercent) == [75, 40])
        #expect(s.windows[0].isFiveHour && s.windows[1].isWeekly)
        #expect(s.balances.map(\.value.zh) == ["$25.00"])
    }
}

@Suite struct ArkParsing {
    let p = ArkProvider()
    /// 样例逐字取自 https://github.com/volcengine/ark-cli 的 arkcli-usage-plan.md；团队版那一项的 `periods` 原文是省略号，这里写成空的。
    static let viewer = """
      "viewer": {
        "auth_method": "sso",
        "is_root": false,
        "user_id": "12345",
        "user_name": "alice",
        "account_id": "210000",
        "profile": "my-profile",
        "tenant": "volc",
        "region": "cn-beijing",
        "project_name": "default"
      }
    """
    static let agentPlan = """
        {
          "product": "agent-plan",
          "edition": "personal",
          "tier": "medium",
          "subscribed": true,
          "periods": [
            { "label": "5h",      "used": 250,    "total": 1000,   "percent": 25,   "reset_at": "2024-05-30T05:26:40+08:00" },
            { "label": "weekly",  "used": 12500,  "total": 50000,  "percent": 25,   "reset_at": "2024-06-06T00:26:40+08:00" },
            { "label": "monthly", "used": 50000,  "total": 200000, "percent": 25,   "reset_at": "2024-06-29T05:06:40+08:00" }
          ]
        }
    """
    static let team = #"{ "product": "agent-plan-team", "edition": "team", "tier": "large", "seat_id": "seat-001", "subscribed": true, "periods": [] }"#

    private func parse(_ items: String...) throws -> (ProviderSnapshot, account: String?) {
        try p.parse(json("{ \(Self.viewer), \"items\": [\(items.joined(separator: ","))] }"), now: now)
    }

    @Test func officialSample() throws {
        let (s, account) = try parse(Self.agentPlan, Self.team)
        #expect(s.windows.map(\.label.zh) == ["5 小时", "每周", "每月"])
        #expect(s.windows.map(\.remainingPercent) == [75, 75, 75])
        #expect(s.windows[0].resetsAt == QuotaDates.iso("2024-05-29T21:26:40Z")) // 北京时间换成 UTC
        #expect(s.windows[0].isFiveHour && s.windows[1].isWeekly)
        #expect(s.plan == "Medium" && s.notes.isEmpty && account == "210000/12345")
    }

    /// 按字段说明写的 Coding Plan：只有百分比，5 小时那一项叫 session，还没用过的周期没有重置时间。
    @Test func bothPlansAreTwoPools() throws {
        let s = try parse(Self.agentPlan, #"{"product":"coding-plan","edition":"personal","subscribed":true,"periods":[{"label":"session","percent":0},{"label":"weekly","percent":60,"reset_at":"2024-06-03T00:00:00+08:00"}]}"#).0
        guard case let .multiPool(pools, _) = s.windowLayout(at: .distantPast).mode else { Issue.record("没有分成两个池"); return }
        #expect(pools.map(\.displayPoolName.zh) == ["Agent Plan", "Coding Plan"])
        #expect(pools[1].fiveHour?.remainingPercent == 100 && pools[1].weekly?.remainingPercent == 40)
    }

    /// 没订阅、只有团队版、查询失败，都不能显示成“还有额度”。
    @Test func noPersonalPlanIsAnError() {
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.ark.noPlan"))) { try parse(#"{"product":"agent-plan","subscribed":false,"periods":[]}"#, Self.team) }
        #expect { try parse(#"{"product":"coding-plan","subscribed":false,"error":"AccessDenied"}"#) } throws: { ($0 as? ProviderError)?.message.zh.contains("AccessDenied") == true }
    }

    /// arkcli 1.0.106 没登录时的真实输出（在空的主目录里运行）：退出码 1，原因在 stderr。
    @Test func signedOutSaysWhatToRun() {
        let stderr = """
        {
          "ok": false,
          "error": {
            "type": "error",
            "message": "not configured, run `arkcli config init --profile default` or `arkcli auth login`",
            "trace_id": "00905afec7c256ebeeb571a0728c8204"
          }
        }
        """
        let error = p.failure(CLIResult(stdout: Data(), stderr: json(stderr), exitCode: 1))
        #expect(error == .authExpired(LocalizedMessage("provider.ark.signedOut")))
        #expect(error.message.zh.contains("arkcli auth login volc-sso"))
    }

    /// npm 装的入口是 node 脚本，应用里没有 node：要找到包里的程序直接运行。目录结构照官方安装后的样子。
    @Test func runsTheProgramInsideTheNpmPackage() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: home) }
        let package = home.appending(path: "lib/node_modules/@volcengine/ark-cli")
        func add(_ path: String) throws -> String {
            let url = package.appending(path: path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o755])
            return url.path
        }
        let script = try add("scripts/run.js")
        let programs = [try add("node_modules/@volcengine/ark-cli-darwin-arm64/bin/arkcli-darwin-arm64"), try add("node_modules/@volcengine/ark-cli-darwin-x64/bin/arkcli-darwin-amd64")]
        let entry = home.appending(path: "arkcli").path
        try fm.createSymbolicLink(atPath: entry, withDestinationPath: script)
        #expect(programs.contains(URL(filePath: ArkProvider.executable(entry)).resolvingSymlinksInPath().path))
        #expect(ArkProvider.executable("/usr/bin/true") == "/usr/bin/true") // 直接下载的程序照原样运行
    }
}

@Suite struct Infra {
    @Test func isoFractionalSecondsNormalized() {
        #expect(QuotaDates.iso("2027-01-15T08:00:00.123456789Z") == QuotaDates.iso("2027-01-15T08:00:00.123Z"))
        #expect(QuotaDates.iso("2027-01-15T08:00:00Z") == now)
    }

    @Test func missingFieldBecomesResponseChanged() {
        #expect {
            try DeepSeekProvider().parse(json(#"{"balance_infos":[{"currency":"CNY"}]}"#), now: now)
        } throws: { error in
            guard case ProviderError.responseChanged(let m) = error else { return false }
            return m.text(in: "en-US").contains("total_balance")
        }
    }

    @Test func hexKeychainOutputDecoded() {
        let hex = Data(#"{"a":1}"#.utf8).map { String(format: "%02x", $0) }.joined()
        #expect(LocalCredentials.decodeHexIfNeeded(hex) == #"{"a":1}"#)
        #expect(LocalCredentials.decodeHexIfNeeded("plain-token") == "plain-token")
    }

    @Test @MainActor func refreshIntervalClampedBetweenOneAndFifteenMinutes() {
        #expect(QuotaSource.clampMinutes(0) == 1)
        #expect(QuotaSource.clampMinutes(1) == 1)
        #expect(QuotaSource.clampMinutes(7) == 7)
        #expect(QuotaSource.clampMinutes(15) == 15)
        #expect(QuotaSource.clampMinutes(30) == 15)

        let testDefaults = UserDefaults(suiteName: "com.local.pulsebar.tests.\(UUID().uuidString)")!
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("pb-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = QuotaStore(defaults: testDefaults, historyStore: QuotaHistoryStore(databaseURL: tempDB))
        #expect(store.defaultRefreshMinutes == 2)
        store.defaultRefreshMinutes = 6
        #expect(testDefaults.integer(forKey: QuotaStore.defaultRefreshKey) == 6)

        let followGlobal = QuotaSource(id: UUID(), providerID: "claude", options: [:], refreshMinutes: nil, addedAt: now)
        let customThree = QuotaSource(id: UUID(), providerID: "claude", options: [:], refreshMinutes: 3, addedAt: now)
        let outOfBounds = QuotaSource(id: UUID(), providerID: "claude", options: [:], refreshMinutes: 99, addedAt: now)

        #expect(store.effectiveRefreshMinutes(for: followGlobal) == 6)
        #expect(store.effectiveRefreshMinutes(for: customThree) == 3)
        #expect(store.effectiveRefreshMinutes(for: outOfBounds) == 15)
    }
}

@Suite struct WindowLayoutPairing {
    @Test func pairsFiveHourAndWeeklyEvenWhenMCPComesFirst() throws {
        // GLM 往往先返回 MCP，再返回 5 小时、每周、每月：配对后主项必须是 5h + 周，且同心环外环固定 5h、次环 周
        let glm = try GLMProvider().parse(json("""
        {"success":true,"data":{"level":"pro","limits":[
          {"type":"TIME_LIMIT","percentage":12},
          {"type":"TOKENS_LIMIT","unit":3,"percentage":38},
          {"type":"TOKENS_LIMIT","unit":6,"percentage":71},
          {"type":"CREDIT_LIMIT","unit":7,"percentage":90}
        ]}}
        """), now: now)
        let layout = glm.windowLayout(at: .distantPast)
        guard case let .paired(fh, wk, poolName, extras) = layout.mode else {
            Issue.record("Expected paired mode, got \(layout.mode)")
            return
        }
        #expect(poolName == nil)
        #expect(fh.id == "5h" && fh.remainingPercent == 62)
        #expect(wk.id == "weekly" && wk.remainingPercent == 29)
        // extras 按紧迫度排序：每月（剩 10%）排在 MCP（剩 88%）前面
        #expect(extras.map(\.id) == ["monthly", "mcp"])
        #expect(layout.ringWindows.map(\.id) == ["5h", "weekly", "monthly"])
    }

    @Test func claudeModelScopedStaysExtraUnderPairedMainWindows() throws {
        let usage = try QuotaJSON.decode(ClaudeProvider.UsageResponse.self, from: json("""
        {"five_hour":{"utilization":40,"resets_at":"2027-01-15T10:00:00Z"},
         "seven_day":{"utilization":55,"resets_at":"2027-01-20T00:00:00Z"},
         "limits":[{"kind":"weekly_scoped","percent":85,"scope":{"model":{"display_name":"Opus 4"}}}]}
        """), what: .verbatim("t"))
        let windows = ClaudeProvider().windows(from: usage)
        let layout = QuotaWindowLayout.build(from: windows, at: .distantPast)
        guard case let .paired(fh, wk, poolName, extras) = layout.mode else {
            Issue.record("Expected paired mode")
            return
        }
        #expect(poolName == nil)
        #expect(fh.id == "5h")
        #expect(wk.id == "weekly")
        #expect(extras.map(\.label.zh) == ["Opus 周"])
    }

    @Test func antigravityAndMiniMaxBuildMultiPoolMatrix() throws {
        let agy = try AntigravityProvider().parse(
            #"{"status":"OK","command":{"data":{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":0.75},{"bucketId":"gemini-weekly","remainingFraction":0.90},{"bucketId":"3p-5h","remainingFraction":0.45},{"bucketId":"3p-weekly","remainingFraction":0.68},{"bucketId":"gemini-argon-wtu-weekly","remainingFraction":0.80}]}]}}}"#,
            now: now
        )
        guard case let .multiPool(pools, extras) = agy.windowLayout(at: .distantPast).mode else {
            Issue.record("Expected multiPool mode")
            return
        }
        #expect(pools.map(\.displayPoolName.zh) == ["Gemini", "Claude"])
        #expect(pools[0].fiveHour?.remainingPercent.rounded() == 75)
        #expect(pools[0].weekly?.remainingPercent.rounded() == 90)
        #expect(pools[1].fiveHour?.remainingPercent.rounded() == 45)
        #expect(pools[1].weekly?.remainingPercent.rounded() == 68)
        #expect(extras.map(\.label.zh) == ["Argon 每周"])

        let mm = try MiniMaxProvider().parse(json("""
        {"base_resp":{"status_code":0},"model_remains":[
          {"model_name":"MiniMax-M3","current_interval_remaining_percent":80,"current_weekly_remaining_percent":40},
          {"model_name":"MiniMax-M2.5","current_interval_remaining_percent":95,"current_weekly_remaining_percent":70}
        ]}
        """), now: now)
        guard case let .multiPool(mmPools, mmExtras) = mm.windowLayout(at: .distantPast).mode else {
            Issue.record("Expected MiniMax multiPool mode")
            return
        }
        #expect(mmPools.map(\.displayPoolName.zh) == ["M3", "M2.5"])
        #expect(mmExtras.isEmpty)
    }

    @Test func crossPoolSingleWindowsDoNotFalselyPair() throws {
        // Codex Pro 主窗口是每周，额外有 Spark 5 小时：属于两个不同池，不应误拼成同一个 5h+周
        let usage = try QuotaJSON.decode(CodexProvider.UsageResponse.self, from: json("""
        {"plan_type":"pro",
         "rate_limit":{"primary_window":{"used_percent":20,"limit_window_seconds":604800}},
         "additional_rate_limits":[{"limit_name":"codex_spark","rate_limit":{"primary_window":{"used_percent":55}}}]}
        """), what: .verbatim("t"))
        let windows = CodexProvider().windows(from: usage, now: now)
        let layout = QuotaWindowLayout.build(from: windows, at: .distantPast)
        guard case let .list(primary, extras) = layout.mode else {
            Issue.record("Expected list mode, got \(layout.mode)")
            return
        }
        #expect(primary.map(\.label.zh) == ["每周", "Spark 5 小时"])
        #expect(extras.isEmpty)
    }
}

extension QuotaHistoryStore {
    /// 只关心周期的测试用：写不进去就让测试失败。
    func recordImmediately(sourceID: UUID, providerID: String, windows: [QuotaWindow], now: Date) {
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.windows = windows
        do {
            try recordImmediately(sourceID: sourceID, providerID: providerID, snapshot: snapshot, now: now)
        } catch {
            Issue.record(error)
        }
    }
}

@Suite struct QuotaCycleHistoryTests {
    private func makeTempStore() -> (QuotaHistoryStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pb-history-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("quota-history.sqlite")
        return (QuotaHistoryStore(databaseURL: dbURL), dir)
    }

    @Test func rollsOverAcrossWeeksAndComputesCompletedWeeklyAverage() {
        let (store, dir) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceID = UUID()
        let week: TimeInterval = 7 * 86400
        let w1Reset = now.addingTimeInterval(2 * 86400)
        let w2Reset = w1Reset.addingTimeInterval(week)
        let w3Reset = w2Reset.addingTimeInterval(week)

        // 第 1 周：20% -> 64%（模拟服务端 resetsAt 有 45 秒抖动，仍应归为同一周期）
        store.recordImmediately(
            sourceID: sourceID, providerID: "claude",
            windows: [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 20, resetsAt: w1Reset, duration: week)],
            now: w1Reset.addingTimeInterval(-3 * 86400)
        )
        store.recordImmediately(
            sourceID: sourceID, providerID: "claude",
            windows: [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 64, resetsAt: w1Reset.addingTimeInterval(45), duration: week)],
            now: w1Reset.addingTimeInterval(-4 * 3600)
        )

        // 第 2 周：跨过重置点后从 8% 用到 80%
        store.recordImmediately(
            sourceID: sourceID, providerID: "claude",
            windows: [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 8, resetsAt: w2Reset, duration: week)],
            now: w1Reset.addingTimeInterval(2 * 3600)
        )
        store.recordImmediately(
            sourceID: sourceID, providerID: "claude",
            windows: [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 80, resetsAt: w2Reset, duration: week)],
            now: w2Reset.addingTimeInterval(-6 * 3600)
        )

        // 第 3 周（当前进行中）：刚用 30%，不应拉低已完成周的均值
        let currentNow = w2Reset.addingTimeInterval(12 * 3600)
        let currentWin = QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 30, resetsAt: w3Reset, duration: week)
        store.recordImmediately(sourceID: sourceID, providerID: "claude", windows: [currentWin], now: currentNow)

        let overview = store.loadOverview(for: sourceID, currentWindows: [currentWin], now: currentNow)
        #expect(overview.summaries.count == 1)
        let summary = overview.summaries[0]
        #expect(summary.cycles.count == 3)
        #expect(summary.completedCount == 2)
        // 周均 = (64 + 80) / 2 = 72%
        #expect(summary.averageUsedPercent?.rounded() == 72)
        #expect(summary.peakCycle?.totalUsedPercent.rounded() == 80)
        #expect(summary.currentCycle?.totalUsedPercent.rounded() == 30)
        #expect(summary.currentCycle?.isClosed == false)
    }

    @Test func accumulatesMidCycleResetCardUsageWithinSameWeek() {
        let (store, dir) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceID = UUID()
        let week: TimeInterval = 7 * 86400
        let reset = now.addingTimeInterval(4 * 86400)

        // 上半周用到 85%
        store.recordImmediately(
            sourceID: sourceID, providerID: "claude",
            windows: [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 85, resetsAt: reset, duration: week)],
            now: now
        )
        // 用了一张重置卡清零到 2%（resetsAt 不变）
        store.recordImmediately(
            sourceID: sourceID, providerID: "claude",
            windows: [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 2, resetsAt: reset, duration: week)],
            now: now.addingTimeInterval(3600)
        )
        // 下半周又用到 60% → 本周真实累计应为 85 + 60 = 145%
        let latestWin = QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 60, resetsAt: reset, duration: week)
        let t2 = now.addingTimeInterval(2 * 86400)
        store.recordImmediately(sourceID: sourceID, providerID: "claude", windows: [latestWin], now: t2)

        let records = store.records(sourceID: sourceID, windowID: "weekly")
        #expect(records.count == 1)
        #expect(records[0].resetCardUses == 1)
        #expect(records[0].baseUsedPercent.rounded() == 85)
        #expect(records[0].totalUsedPercent.rounded() == 145)
        #expect(records[0].peakUsedPercent.rounded() == 85)
    }

    @Test func excludesIncompleteTailFromAverageAndProjectsFirstWeek() {
        let (store, dir) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let week: TimeInterval = 7 * 86400

        // 1. 首周刚开始记录，进程过半（已过 3.5 天，消耗 36%）：预计周耗约 72%
        let firstWeekSource = UUID()
        let firstReset = now.addingTimeInterval(3.5 * 86400)
        let firstWin = QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 36, resetsAt: firstReset, duration: week)
        store.recordImmediately(sourceID: firstWeekSource, providerID: "codex", windows: [firstWin], now: now)
        let firstSummary = store.loadOverview(for: firstWeekSource, currentWindows: [firstWin], now: now).summaries.first
        #expect(firstSummary?.averageUsedPercent == nil)
        #expect(firstSummary?.projectedCurrentPercent?.rounded() == 72)

        // 2. 尾段缺失剔除：第 1 周周二看到 15% 后合盖休假 5 天，直到第 2 周才开机；第 2 周完整观测到 70% 并进入第 3 周
        let sourceID = UUID()
        let r1 = now.addingTimeInterval(5 * 86400)
        let r2 = r1.addingTimeInterval(week)
        let r3 = r2.addingTimeInterval(week)
        store.recordImmediately(
            sourceID: sourceID, providerID: "codex",
            windows: [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 15, resetsAt: r1, duration: week)],
            now: now // 距 r1 还有 5 天 (> 36h)
        )
        store.recordImmediately(
            sourceID: sourceID, providerID: "codex",
            windows: [QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 70, resetsAt: r2, duration: week)],
            now: r2.addingTimeInterval(-3 * 3600) // 完整观测到第 2 周末尾
        )
        let w3 = QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 10, resetsAt: r3, duration: week)
        let t3 = r2.addingTimeInterval(3600)
        store.recordImmediately(sourceID: sourceID, providerID: "codex", windows: [w3], now: t3)

        let summary = store.loadOverview(for: sourceID, currentWindows: [w3], now: t3).summaries.first
        // 第 1 周被标为 isIncompleteTail 排除，完整周均只取第 2 周的 70%
        #expect(summary?.completedCount == 1)
        #expect(summary?.averageUsedPercent?.rounded() == 70)
    }

    @Test func skipsIdleZeroShortWindowsAndSummarizesActiveSessions() throws {
        let (store, dir) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceID = UUID()
        let fiveH: TimeInterval = 5 * 3600
        let week: TimeInterval = 7 * 86400
        let wReset = now.addingTimeInterval(4 * 86400)

        // 空闲 0% 的 5h 窗口不建档
        store.recordImmediately(
            sourceID: sourceID, providerID: "claude",
            windows: [
                QuotaWindow(id: "5h", label: LocalizedMessage("window.fiveHour"), usedPercent: 0, resetsAt: now.addingTimeInterval(fiveH), duration: fiveH),
                QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 12, resetsAt: wReset, duration: week),
            ],
            now: now
        )
        #expect(store.records(sourceID: sourceID, windowID: "5h").isEmpty)

        // 两轮有消耗的 5h 会话：40% 与 98%（触顶）
        let s1Reset = now.addingTimeInterval(fiveH)
        store.recordImmediately(
            sourceID: sourceID, providerID: "claude",
            windows: [QuotaWindow(id: "5h", label: LocalizedMessage("window.fiveHour"), usedPercent: 40, resetsAt: s1Reset, duration: fiveH)],
            now: now.addingTimeInterval(600)
        )
        let s2Reset = s1Reset.addingTimeInterval(fiveH)
        let latest5h = QuotaWindow(id: "5h", label: LocalizedMessage("window.fiveHour"), usedPercent: 98, resetsAt: s2Reset, duration: fiveH)
        let latestWeekly = QuotaWindow(id: "weekly", label: LocalizedMessage("window.weekly"), usedPercent: 35, resetsAt: wReset, duration: week)
        let t2 = s1Reset.addingTimeInterval(600)
        store.recordImmediately(sourceID: sourceID, providerID: "claude", windows: [latest5h, latestWeekly], now: t2)

        let overview = store.loadOverview(for: sourceID, currentWindows: [latest5h, latestWeekly], now: t2)
        let short = try #require(overview.short.first)
        #expect(short.recentCount == 2)
        #expect(short.maxedOutCount == 0) // 98% 还没用满
        #expect(short.averageUsedPercent == 40) // 进行中的 98% 不算进平均
        #expect(short.rounds.map(\.totalUsedPercent) == [40, 98])
        #expect(overview.summaries.map(\.windowID) == ["weekly"])
    }

    /// 两个额度池各算各的；7 天以前的不计入汇总，但图上还在。
    @Test func shortWindowsAreSeparateAndSummaryCoversSevenDays() throws {
        let (store, dir) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceID = UUID()
        let fiveH: TimeInterval = 5 * 3600
        func use(_ id: String, _ used: Double, daysAgo: Double) {
            let start = now.addingTimeInterval(-daysAgo * 86400)
            store.recordImmediately(sourceID: sourceID, providerID: "antigravity", windows: [
                QuotaWindow(id: id, label: .verbatim(id), usedPercent: used, resetsAt: start.addingTimeInterval(fiveH), duration: fiveH),
            ], now: start.addingTimeInterval(fiveH - 60))
        }
        use("gemini-5h", 10, daysAgo: 9)
        use("gemini-5h", 100, daysAgo: 2)
        use("3p-5h", 80, daysAgo: 1.5)
        use("gemini-5h", 20, daysAgo: 1)
        use("gemini-5h", 5, daysAgo: 0.1) // 进行中
        let short = store.loadOverview(for: sourceID, currentWindows: [], now: now).short
        let gemini = try #require(short.first { $0.windowID == "gemini-5h" })
        #expect((gemini.recentCount, gemini.averageUsedPercent, gemini.maxedOutCount) == (3, 60, 1))
        #expect(gemini.rounds.map(\.totalUsedPercent) == [10, 100, 20, 5])
        #expect(short.first { $0.windowID == "3p-5h" }?.rounds.map(\.totalUsedPercent) == [80])
    }

    /// 到点后服务端先返回 0% 且不带重置时间：是正常重置，不是重置卡。
    @Test func naturalResetIsNotAResetCard() {
        let (store, dir) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceID = UUID()
        func see(_ used: Double, resetsAt: Date?, at time: Date) {
            store.recordImmediately(sourceID: sourceID, providerID: "antigravity", windows: [
                QuotaWindow(id: "3p-5h", label: LocalizedMessage("window.pool.fiveHour", ["name": "Claude"]), usedPercent: used, resetsAt: resetsAt, duration: 5 * 3600),
            ], now: time)
        }
        let reset = now.addingTimeInterval(3600)
        see(93, resetsAt: reset, at: now)
        see(0, resetsAt: nil, at: reset.addingTimeInterval(85))
        let records = store.records(sourceID: sourceID, windowID: "3p-5h")
        #expect(records.map(\.totalUsedPercent) == [93])
        #expect(records.map(\.resetCardUses) == [0])
        #expect(records.map(\.isClosed) == [true])
    }
}

// MARK: - Kimi 开放平台

/// 样例取自官方文档：https://platform.kimi.com/docs/api/balance
@Suite struct MoonshotParsing {
    let p = MoonshotProvider()

    private func reply(available: String, voucher: String, cash: String) -> Data {
        json(#"{"code":0,"data":{"available_balance":\#(available),"voucher_balance":\#(voucher),"cash_balance":\#(cash)},"scode":"0x0","status":true}"#)
    }

    @Test(arguments: [("china", "¥49.59", "现金 ¥3.00 · 代金券 ¥46.59", "CNY"), ("international", "$49.59", "现金 $3.00 · 代金券 $46.59", "USD")])
    func balanceFollowsTheSiteCurrency(region: String, total: String, detail: String, currency: String) throws {
        let s = try p.parse(reply(available: "49.58894", voucher: "46.58893", cash: "3.00001"), regionID: region, now: now)
        #expect(s.balances.map(\.value.zh) == [total])
        #expect(s.balances[0].detail?.zh == detail)
        #expect(s.balanceAmounts == [BalanceAmount(currency: currency, kind: .total, value: 49.58894)])
        #expect(s.notes.isEmpty)
    }

    /// 现金是负数表示欠费；这时可用余额等于代金券，代金券也没有就不能用了。
    @Test func arrearsStayNegative() throws {
        let covered = try p.parse(reply(available: "10", voucher: "10", cash: "-1234.5"), regionID: "china", now: now)
        #expect(covered.balances[0].value.zh == "¥10.00")
        #expect(covered.balances[0].detail?.zh == "现金 -¥1,234.50 · 代金券 ¥10.00")
        // 走势用这里的合计算还能用几天，欠费不能算进去。
        #expect(covered.balanceAmounts?.reduce(0) { $0 + $1.value } == 10)
        #expect(covered.notes.isEmpty)
        let empty = try p.parse(reply(available: "0", voucher: "0", cash: "-3"), regionID: "china", now: now)
        #expect(empty.notes.map(\.key) == ["provider.moonshot.unavailable"])
    }

    /// 状态码 200 也可能是业务错误，不能当成没有余额。
    @Test func businessErrorIsNotAnEmptyBalance() {
        #expect(throws: ProviderError.vendor(LocalizedMessage("error.vendorReply", [
            "provider": "Kimi Open Platform", "reason": LocalizedMessage("provider.minimax.statusCode", ["code": 5]),
        ]))) { try p.parse(json(#"{"code":5,"data":null,"scode":"0x5","status":false}"#), regionID: "china", now: now) }
    }
}

// MARK: - Factory Droid

/// 字段按官方接口定义写：https://docs.factory.com/openapi.json 的 `GetBillingTokenLimits200ResponseBody`
@Suite struct FactoryParsing {
    let p = FactoryProvider()

    private func reply(standard: String, core: String, extra: String = "") -> Data {
        json(#"{"usesTokenRateLimitsBilling":true,"hasActiveSubscription":true,"overagePreference":"droidCore","canManageOverage":true,"limits":{"standard":\#(standard),"core":\#(core)}\#(extra)}"#)
    }
    private let idle = #"{"usedPercent":0,"windowEnd":null,"secondsRemaining":null}"#
    private let unlimited = #"{"usedPercent":0,"windowEnd":null,"secondsRemaining":null,"unlimited":true}"#

    @Test func twoPoolsWithTheirOwnWindows() throws {
        let s = try p.parse(reply(standard: #"{"fiveHour":{"usedPercent":100,"windowEnd":"2027-01-15T10:00:00.000Z","secondsRemaining":7200},"weekly":{"usedPercent":40,"windowEnd":"2027-01-20T00:00:00.000Z","secondsRemaining":403200},"monthly":{"usedPercent":12,"windowEnd":"2027-02-01T00:00:00.000Z","secondsRemaining":1440000}}"#,
                                  core: #"{"fiveHour":\#(idle),"weekly":\#(idle),"monthly":{"usedPercent":3,"windowEnd":"2027-02-01T00:00:00.000Z","secondsRemaining":1440000}}"#,
                                  extra: #","extraUsageBalanceCents":1234"#), now: now)
        #expect(s.windows.map(\.label.zh) == ["标准模型 5 小时", "标准模型 每周", "标准模型 每月", "Droid Core 5 小时", "Droid Core 每周", "Droid Core 每月"])
        #expect(s.windows.map(\.usedPercent) == [100, 40, 12, 0, 0, 3])
        #expect(s.windows[0].resetsAt == now.addingTimeInterval(7200))
        // 还没开始的窗口没有重置时间
        #expect(s.windows[3].resetsAt == nil)
        // 5 小时、每周提醒靠这两个判断
        #expect(s.windows.map(\.isFiveHour) == [true, false, false, true, false, false])
        #expect(s.windows.map(\.isWeekly) == [false, true, false, false, true, false])
        guard case let .multiPool(pools, _) = s.windowLayout(at: .distantPast).mode else { Issue.record("expected two pools"); return }
        #expect(pools.map(\.displayPoolName.zh) == ["标准模型", "Droid Core"])
        #expect(s.balances.map(\.value.zh) == ["$12.34"])
    }

    /// 不限量的窗口接口也写 0%，不能画成满额。
    @Test func unlimitedWindowsAreNotDrawn() throws {
        let s = try p.parse(reply(standard: #"{"fiveHour":\#(unlimited),"weekly":\#(unlimited),"monthly":\#(unlimited)}"#,
                                  core: #"{"fiveHour":\#(idle),"weekly":\#(idle),"monthly":\#(unlimited)}"#), now: now)
        #expect(s.windows.map(\.id) == ["core-5h", "core-weekly"])
        #expect(s.balances.map(\.label.zh) == ["标准模型 5 小时", "标准模型 每周", "标准模型 每月", "Droid Core 每月"])
        #expect(Set(s.balances.map(\.value.zh)) == ["不限"])
    }

    @Test(arguments: [(false, "provider.factory.noPlan"), (true, "provider.factory.noLimits")])
    func missingLimitsAreAnErrorNotAnEmptyQuota(subscribed: Bool, key: String) {
        #expect(throws: ProviderError.vendor(LocalizedMessage(key))) {
            try p.parse(json(#"{"usesTokenRateLimitsBilling":false,"hasActiveSubscription":\#(subscribed),"overagePreference":null,"canManageOverage":false}"#), now: now)
        }
    }
}

// MARK: - 阶跃 Step Plan

/// 样例取自官方文档：https://platform.stepfun.com/docs/zh/step-plan/usage.md
@Suite struct StepFunParsing {
    let p = StepFunProvider()

    private let monthly = #"{"type":"subscription","total":"1600000000","remaining":"983000000","used_percent":38.5625,"resets_at_ms":null,"expires_at_ms":1769875200000}"#

    private func reply(buckets: [String], windows: String = "[]", state: String = "known", allowed: String = #"true,"reason":null"#, subscriptionEnds: String = "1769875200000") -> Data {
        json(#"{"schema_version":1,"observed_at_ms":1767196800000,"scope":"personal_account","account":{"id":"123456789012345678"},"plan":{"state":"known","family":"token","name":"Token-Plus-月付-官方原价","subscription":{"id":"123456","expires_at_ms":\#(subscriptionEnds)}},"quota":{"state":"\#(state)","allowed":\#(allowed),"windows":\#(windows),"credit_buckets":[\#(buckets.joined(separator: ","))]}}"#)
    }

    /// 官方样例：到期时间不能当成重置时间。
    @MainActor @Test func expiryIsNotAReset() throws {
        let (s, account) = try p.parse(reply(buckets: [monthly]), now: now)
        #expect(account == "123456789012345678")
        #expect(s.plan == "Token-Plus")
        #expect(s.windows.map(\.usedPercent) == [38.5625])
        #expect(s.windows[0].resetsAt == nil)
        let expiry = Date(timeIntervalSince1970: 1_769_875_200)
        #expect(s.windows[0].expiresAt == expiry)
        #expect(s.quotaBalances?.first?.expiresAt == expiry && s.quotaBalances?.first?.unit == "credits")
        let day = expiry.addingTimeInterval(-86400 * 2)
        #expect(QuotaFormat.resetText(s.windows[0], now: day) == t("quota.credit.expiresIn", ["duration": try #require(QuotaFormat.until(expiry, now: day))]))
        #expect(s.balances.map(\.value.zh) == ["983M"])
        #expect(s.balances[0].detail?.zh == "共 1,600M Credit · 2026-02-01 00:00（北京时间）到期")
        #expect(s.notes.isEmpty)
        // 缓存读回来到期时间还在
        #expect(try JSONDecoder().decode(ProviderSnapshot.self, from: JSONEncoder().encode(s)) == s)
    }

    /// 每个桶单独显示，先到期的在前；同类的名称不能重复。年付的订阅另写到期时间。
    @Test func bucketsStaySeparate() throws {
        func pack(_ remaining: String, _ percent: String, _ expires: String) -> String {
            #"{"type":"addon","total":"400000000","remaining":"\#(remaining)","used_percent":\#(percent),"resets_at_ms":null,"expires_at_ms":\#(expires)}"#
        }
        let (s, _) = try p.parse(reply(buckets: [pack("400000000", "0", "1771000000000"), monthly, pack("500000", "99.875", "1769000000000")], subscriptionEnds: "1798732800000"), now: now)
        #expect(s.windows.map(\.id) == ["addon", "subscription", "addon-2"])
        #expect(s.windows.map(\.label.zh) == ["其他额度 addon", "套餐额度", "其他额度 addon 2"])
        #expect(s.windows.map(\.usedPercent) == [99.875, 38.5625, 0])
        #expect(s.balances.map(\.value.zh) == ["0.5M", "983M", "400M"])
        #expect(s.notes.map(\.zh) == ["订阅 2027-01-01 00:00（北京时间）到期，套餐额度在这之前按月发放"])
    }

    /// 到期作废的点数不是周期额度：首月、加油包到期后序号前移、跨月，都不能留下历史，详情页也不留空的趋势卡片。
    @MainActor @Test func expiringCreditsLeaveNoHistory() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pb-step-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = QuotaHistoryStore(databaseURL: folder.appending(path: "history.sqlite")), id = UUID()
        let start = Date(timeIntervalSince1970: 1_767_196_800) // 离样例里的到期时间正好 31 天
        func bucket(_ type: String, _ percent: Double, days: Double, resets: String = "null") -> String {
            #"{"type":"\#(type)","total":"1000","remaining":"500","used_percent":\#(percent),"resets_at_ms":\#(resets),"expires_at_ms":\#(Int((start.timeIntervalSince1970 + days * 86400) * 1000))}"#
        }
        func see(_ buckets: [String], day: Double) async throws -> QuotaStore.Entry {
            let at = start.addingTimeInterval(day * 86400), s = try p.parse(reply(buckets: buckets), now: at).0
            try await store.record(sourceID: id, providerID: "stepfun", snapshot: s, at: at)
            return QuotaStore.Entry(source: QuotaSource(id: id, providerID: "stepfun", options: [:], addedAt: start), provider: p, state: .init(snapshot: s), effectiveRefreshMinutes: 2)
        }
        _ = try await see([bucket("subscription", 0, days: 31), bucket("addon", 100, days: 3), bucket("addon", 0, days: 10)], day: 0)
        _ = try await see([bucket("subscription", 2, days: 31), bucket("addon", 100, days: 3), bucket("addon", 17, days: 10)], day: 1.5)
        _ = try await see([bucket("subscription", 85, days: 31), bucket("addon", 17, days: 10)], day: 3.5) // 先到期的没了，另一个的序号前移
        let entry = try await see([bucket("subscription", 17, days: 59)], day: 32)
        for window in ["subscription", "addon", "addon-2"] { #expect(store.records(sourceID: id, windowID: window).isEmpty) }
        #expect(try await store.samples(id, now: start.addingTimeInterval(32 * 86400)).isEmpty)
        #expect(QuotaTrendCard.isEmpty(entry, QuotaTrendData(now: now, calendar: .current)))
        // 同步到别的电脑上，窗口没有到期时间。
        let remote = QuotaStore.Entry(source: entry.source, provider: p, state: .init(snapshot: SyncState.Snapshot(entry.state.snapshot!).local), effectiveRefreshMinutes: 0)
        #expect(QuotaTrendCard.isEmpty(remote, QuotaTrendData(now: now, calendar: .current)))

        // 给了重置时间的，照常当周期额度。
        let resetting = try await see([bucket("subscription", 17, days: 59, resets: "1772380800000")], day: 33)
        #expect(store.records(sourceID: id, windowID: "subscription").count == 1)
        #expect(!QuotaTrendCard.isEmpty(resetting, QuotaTrendData(now: now, calendar: .current)))
    }

    @Test func missingQuotaIsAnError() {
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.stepfun.noPlan"))) { try p.parse(reply(buckets: []), now: now) }
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.stepfun.unknownState", ["state": "unknown"]))) { try p.parse(reply(buckets: [monthly], state: "unknown"), now: now) }
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.stepfun.windowsUnsupported"))) { try p.parse(reply(buckets: [], windows: #"[{"any":1}]"#), now: now) }
    }

    /// 还有额度也可能不让调用；读不懂的时间窗口也要说出来。
    @Test func blockedAndUnreadableWindowsAreNoted() throws {
        let (s, _) = try p.parse(reply(buckets: [monthly], windows: #"[{"any":1}]"#, allowed: #"false,"reason":"risk_control""#), now: now)
        #expect(s.notes == [LocalizedMessage("provider.stepfun.blocked", ["reason": "risk_control"]), LocalizedMessage("provider.stepfun.windowsUnsupported")])
    }
}

// MARK: - GitHub Copilot

/// 字段按官方 SDK 的类型定义写：https://github.com/microsoft/copilot-sdk 的 nodejs/src/generated/rpc.ts、session-events.ts。
/// 没登录的回答是 Copilot CLI 1.0.130-12 实际返回的。
@Suite struct CopilotParsing {
    let p = CopilotProvider()

    private static func frame(_ body: String) -> Data { Data("Content-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8) }
    private let hello = frame(#"{"jsonrpc":"2.0","method":"account.authChanged","params":{}}"#)
        + frame(#"{"jsonrpc":"2.0","id":1,"result":{"ok":true,"protocolVersion":4,"version":"1.0.130-12"}}"#)

    private func quota(meters: String, details: String = "") -> Data {
        hello + Self.frame(#"{"jsonrpc":"2.0","id":2,"result":{"meters":[\#(meters)]\#(details),"quotaSnapshots":{"premium_interactions":{"remainingPercentage":0}}}}"#)
    }
    private let identity = frame(#"{"jsonrpc":"2.0","id":3,"result":{"authInfo":{"type":"user","host":"https://github.com","login":"OctoCat"}}}"#)

    @Test func windowsUnlimitedAndUnknown() throws {
        let output = quota(meters: #"""
        {"id":"premium_interactions","percentRemaining":25.5,"resetsAt":"2027-01-15T10:00:00Z","unlimited":false,"windowDuration":"PT5H","windowDisplayName":"5-hour"},
        {"id":"premium_interactions","percentRemaining":80,"resetsAt":"2027-01-20T00:00:00Z","unlimited":false,"windowDuration":"P1W"},
        {"id":"premium_interactions","percentRemaining":0,"resetsAt":"2027-02-01T00:00:00Z","unlimited":false,"windowDuration":"P1M","windowDisplayName":"Monthly"},
        {"id":"chat","percentRemaining":null,"unlimited":true,"windowDuration":"P1M"},
        {"id":"completions","percentRemaining":null,"unlimited":false}
        """#, details: #","details":{"provider":"copilot","snapshots":{"premium_interactions":{"entitlementRequests":1500,"usedRequests":1512.5,"overage":12.5,"isUnlimitedEntitlement":false,"overageAllowedWithExhaustedQuota":true,"remainingPercentage":0,"usageAllowedWithExhaustedQuota":true,"tokenBasedBilling":true}}}"#)
        let (s, account) = try p.parse(output + identity, now: now)
        #expect(account == "https://github.com/octocat")
        #expect(s.windows.map(\.label.zh) == ["AI Credits 5 小时", "AI Credits 每周", "AI Credits 每月"])
        #expect(s.windows.map(\.usedPercent) == [74.5, 20, 100])
        #expect(s.windows.map(\.isFiveHour) == [true, false, false])
        #expect(s.windows.map(\.isWeekly) == [false, true, false])
        #expect(s.windows[2].duration == 31 * 86400.0) // 从 2 月 1 日往前推一个月
        #expect(Set(s.windows.map(\.id)).count == 3)
        // 不限量和不知道的都不画环
        #expect(s.balances.map(\.label.zh) == ["AI Credits 已用", "聊天 每月", "代码补全 额度"])
        #expect(s.balances.map(\.value.zh) == ["1,512.5 / 1,500", "不限", "剩余未知"])
        #expect(s.balances[0].detail?.zh == "另有超出套餐的用量 12.5")
    }

    @Test(arguments: [("P1M", 720), ("P1W", 168), ("PT5H", 5), ("P1DT12H", 36), ("PT30M", 0.5), ("weekly", nil)] as [(String, Double?)])
    func readsDurations(text: String, hours: Double?) { #expect(CopilotProvider.seconds(text, endingAt: nil) == hours.map { $0 * 3600 }) }

    /// 空的 `meters` 是不知道；没有 `meters` 是 CLI 太旧，不能退回已弃用的 `quotaSnapshots`。
    @Test func missingReadingsAreNotExhaustion() {
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.copilot.noReading"))) { try p.parse(quota(meters: ""), now: now) }
        let outdated = ProviderError.notConfigured(LocalizedMessage("provider.copilot.outdated", ["version": "1.0.130"]))
        #expect(throws: outdated) {
            try p.parse(hello + Self.frame(#"{"jsonrpc":"2.0","id":2,"result":{"quotaSnapshots":{"premium_interactions":{"remainingPercentage":40}}}}"#), now: now)
        }
        #expect(throws: outdated) { try p.parse(Self.frame(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32601,"message":"Unhandled method account.getQuota"}}"#), now: now) }
        for stderr in ["error: unknown option '--headless'", "Error: unknown flag: --headless", "env: node: No such file or directory"] {
            #expect(p.failure(stopped: CLIResult(stdout: Data(), stderr: Data(stderr.utf8), exitCode: 1)) == outdated)
        }
        #expect(throws: ProviderError.authExpired(LocalizedMessage("provider.copilot.signedOut"))) {
            try p.parse(hello + Self.frame(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"Request account.getQuota failed with message: Not authenticated. Please authenticate first."}}"#), now: now)
        }
    }

    /// 启动后它会先推一条带用户名的登录通知；这时退出，错误里不能有它。
    @Test func earlyExitDoesNotLeakTheAccount() {
        let notice = Self.frame(#"{"jsonrpc":"2.0","method":"account.authChanged","params":{"authInfo":{"host":"https://github.com","login":"octocat"}}}"#)
        func reason(_ stderr: String) -> ProviderError { p.failure(stopped: CLIResult(stdout: notice, stderr: Data(stderr.utf8), exitCode: 1)) }
        #expect(reason("socket closed\n") == .toolFailed(LocalizedMessage("error.vendorReply", ["provider": "Copilot CLI", "reason": "socket closed"])))
        #expect(reason("") == .toolFailed(LocalizedMessage("error.vendorReply", ["provider": "Copilot CLI", "reason": "exit 1"])))
    }

    /// 旧版的“登录的是谁”可能带着令牌：看到 `meters` 才能问。CLI 反过来发的请求编号可能重复，不算回答。
    @Test func asksWhoIsSignedInOnlyAfterSeeingMeters() {
        let progress = CopilotProvider.dialogue.progress
        let full = quota(meters: #"{"id":"chat","percentRemaining":1,"unlimited":false}"#)
        #expect(progress(0, full.dropLast()) == .waiting)
        #expect(progress(0, hello + Self.frame(#"{"jsonrpc":"2.0","id":2,"method":"ui.prompt","params":{}}"#)) == .waiting)
        #expect(progress(0, full) == .next)
        #expect(progress(0, hello + Self.frame(#"{"jsonrpc":"2.0","id":2,"result":{"quotaSnapshots":{}}}"#)) == .finished)
        #expect(progress(0, hello + Self.frame(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32603,"message":"x"}}"#)) == .finished)
        #expect(progress(1, full) == .waiting)
        #expect(progress(1, full + identity) == .finished)
    }

    /// npm 装的入口是 node 脚本；平台包可能在它里面，也可能在它旁边。
    @Test(arguments: ["copilot/node_modules/@github", "."]) func runsTheProgramInsideTheNpmPackage(parent: String) throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appending(path: UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: home) }
        let scope = home.appending(path: "lib/node_modules/@github")
        func add(_ path: String) throws -> String {
            let url = scope.appending(path: path).standardizedFileURL
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o755])
            return url.path
        }
        let script = try add("copilot/npm-loader.js")
        let programs = try ["arm64", "x64"].map { try add("\(parent)/copilot-darwin-\($0)/copilot") }
        let entry = home.appending(path: "copilot").path
        try fm.createSymbolicLink(atPath: entry, withDestinationPath: script)
        #expect(programs.contains(CopilotProvider.executable(entry)))
        #expect(CopilotProvider.executable("/usr/bin/true") == "/usr/bin/true")
    }
}

/// 问答式的程序：无论怎么结束，都不能留下进程。
@Suite struct CLIDialogueTests {
    private let dialogue = CLIDialogue(requests: [Data("one\n".utf8), Data("two\n".utf8)], progress: { index, output in
        String(decoding: output, as: UTF8.self).contains(index == 0 ? "got one" : "got two") ? .next : .waiting
    })

    private func run(_ script: String, timeout: TimeInterval) async throws -> CLIResult {
        try await CLIRunner.run("/bin/sh", ["-c", "echo pid $$; " + script], timeout: timeout, dialogue: dialogue)
    }

    private func isGone(_ output: Data) -> Bool {
        let pid = String(decoding: output, as: UTF8.self).split(separator: "\n").first.flatMap { Int32($0.dropFirst(4)) }!
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    @Test func sendsTheNextRequestAfterTheAnswerThenClosesInput() async throws {
        let result = try await run("while read line; do echo got $line; done; echo closed", timeout: 20)
        #expect(result.stdoutText.contains("got one\ngot two\nclosed"))
        #expect(result.exitCode == 0)
        #expect(isGone(result.stdout))
    }

    /// 答完不肯退出，连 SIGTERM 都不理：结束它，答案照用。
    @Test func answeredButStuckProgramIsKilled() async throws {
        let result = try await run("trap '' TERM; read a; echo got $a; read b; echo got $b; while :; do sleep 0.2; done", timeout: 60)
        #expect(result.stdoutText.contains("got two"))
        #expect(isGone(result.stdout))
    }

    @Test func silentProgramTimesOutAndIsKilled() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "pb-pid-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: ProviderError.toolFailed(LocalizedMessage("error.tool.timeout", ["tool": "sh", "seconds": 1]))) {
            try await run("echo pid $$ > '\(file.path)'; trap '' TERM; while :; do sleep 0.2; done", timeout: 1)
        }
        #expect(isGone(try Data(contentsOf: file)))
    }

    /// nvm 之类把 node 和脚本放在一个目录里，这个目录不在应用的 PATH 里。
    @Test func scriptFindsTheInterpreterBesideIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "pb-node-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, text) in [("pb-node", "#!/bin/sh\necho ran $1\n"), ("tool", "#!/usr/bin/env pb-node\n")] {
            let file = folder.appending(path: name)
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let result = try await CLIRunner.run(folder.appending(path: "tool").path, [], timeout: 20)
        #expect(result.stdoutText.hasPrefix("ran "))
    }

    /// 已经退出的程序再写会收到 SIGPIPE，不能把应用带走。
    @Test func programThatExitsAtOnceReportsItsError() async throws {
        let result = try await run("exec 0<&-; echo got one; sleep 0.3; echo 'unknown option' >&2; exit 3", timeout: 20)
        #expect(result.exitCode == 3)
        #expect(result.stderrText.contains("unknown option"))
    }
}

// MARK: - Mistral

/// 样例取自官方开源的 mistral-vibe：https://github.com/mistralai/mistral-vibe 的 tests/app_server/test_billing.py ；数字写成字符串的见 https://docs.mistral.ai/api/endpoint/beta/billing
@Suite struct MistralParsing {
    let p = MistralProvider()

    @Test func windowsOfEachBudget() throws {
        let s = try p.parse(json("""
        {"vibe_budget":{"usage_percentage":42.5,"initial_budget":300.0,"currency":"EUR","reset_at":"2027-02-01T00:00:00Z","payg_enabled":false,"windows":[
           {"name":"month","counts_for":"customer","amount":300.0,"used":127.5,"usage_percentage":42.5,"resets_at":"2027-02-01T00:00:00Z"},
           {"name":"week","counts_for":"user","amount":100.0,"used":70.0,"usage_percentage":"70","resets_at":"2027-01-20T09:00:00Z"},
           {"name":"5h","counts_for":"user","amount":50.0,"used":0.0,"usage_percentage":0.0,"resets_at":null},
           {"name":"day","counts_for":"user","amount":50.0,"used":5.0,"usage_percentage":10.0,"resets_at":null}]},
         "api_budget":{"initial_budget":"300","reset_at":"2027-02-01T00:00:00Z","usage_percentage":"3.5"}}
        """), now: now)
        #expect(s.windows.map(\.label.zh) == ["Vibe 每月", "Vibe 每周", "Vibe 5 小时", "Vibe day 额度", "API 每月"])
        #expect(s.windows.map(\.usedPercent) == [42.5, 70, 0, 10, 3.5])
        #expect(s.windows.map(\.isWeekly) == [false, true, false, false, false])
        #expect(s.windows.map(\.isFiveHour) == [false, false, true, false, false])
        #expect(s.windows[2].resetsAt == nil)
        #expect(s.windows[4].resetsAt == QuotaDates.iso("2027-02-01T00:00:00Z"))
    }

    /// 套餐里没有的额度接口也写 0%，不能画成满额。金额移除以后只看 `included`。
    @Test func budgetsOutsideThePlanAreLeftOut() throws {
        let s = try p.parse(json(#"{"vibe_budget":{"usage_percentage":42.5,"included":true,"reset_at":"2027-02-01T00:00:00Z"},"api_budget":{"usage_percentage":0,"initial_budget":0,"reset_at":null}}"#), now: now)
        #expect(s.windows.map(\.id) == ["vibe-month"])
        #expect(s.windows.map(\.label.zh) == ["每月"]) // 只有一份额度，不用写是哪份
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.mistral.noAllowance"))) {
            try p.parse(json(#"{"vibe_budget":{"usage_percentage":0,"included":false,"initial_budget":300},"api_budget":null}"#), now: now)
        }
    }
}

// MARK: - xAI API

/// 样例取自官方文档：https://docs.x.ai/developers/rest-api-reference/management/billing 、 /management/auth
@Suite struct XAIParsing {
    let p = XAIProvider()

    private func balance(_ total: String) -> Data { json(#"{"changes":[{"teamId":"65c1e471-205f-4566-9c5a-07198bcdf4ce","changeOrigin":"PURCHASE","topupStatus":"SUCCEEDED","amount":{"val":"-1000"}}],"total":{"val":"\#(total)"}}"#) }
    private func invoice(used: String, owed: String = "0") -> Data {
        json(#"{"coreInvoice":{"lines":[],"amountBeforeVat":"\#(owed)","vatCost":"0","amountAfterVat":"\#(owed)","totalWithCorr":{"val":"0"},"prepaidCredits":{"val":"-4500"},"prepaidCreditsUsed":{"val":"\#(used)"}},"effectiveSpendingLimit":"20000","defaultCredits":"0","billingCycle":{"year":2025,"month":11}}"#)
    }

    /// 金额的符号是反的，单位是美分；这个月花掉的还没从余额里扣。
    @Test func signsAreReversedAndThisMonthIsDeducted() throws {
        let s = try p.parse(balance: balance("-1000"), invoice: invoice(used: "-250"), now: now)
        #expect(s.balances.map(\.value.zh) == ["$7.50"])
        #expect(s.balances[0].detail?.zh == "账面 $10.00 · 本月已用、还没入账 $2.50")
        #expect(s.balanceAmounts == [BalanceAmount(currency: "USD", kind: .toppedUp, value: 7.5)])
    }

    /// 预付用完后的花费月底另付，不从余额里扣。
    @Test func invoiceIsShownApart() throws {
        let s = try p.parse(balance: balance("-1000"), invoice: invoice(used: "-1000", owed: "321"), now: now)
        #expect(s.balances.map(\.value.zh) == ["$0.00", "$3.21"])
    }

    @Test func billingNeedsATeamKey() throws {
        #expect(try p.parseTeam(json(#"{"apiKeyId":"b86ba29d-9f47-4b3a-a6ae-e69432d5f0dc","teamId":"65c1e471-205f-4566-9c5a-07198badf4ce","scope":"SCOPE_TEAM","scopeId":"65c1e471-205f-4566-9c5a-07198badf4ce","acls":[]}"#)) == "65c1e471-205f-4566-9c5a-07198badf4ce")
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.xai.organizationKey"))) {
            try p.parseTeam(json(#"{"scope":"SCOPE_ORGANIZATION","scopeId":"65c1e471-205f-4566-9c5a-07198badf4ce"}"#))
        }
    }
}

// MARK: - Sakana AI

/// 样例取自官方开源的 SakanaCode：https://github.com/SakanaAI/SakanaCode 的 core/src/providers.rs
@Suite struct SakanaParsing {
    let p = SakanaProvider()

    @Test func windowsAndBalance() throws {
        let s = try p.parse(json("""
        {"billing_mode":"subscription","plan":null,"window_seconds":18000,
         "window_usage":{"usage_percent":10.164691041666666,"reset_at":"2027-01-15T10:43:32Z"},
         "weekly_usage":{"usage_percent":13.250057826086955,"reset_at":"2027-01-18T00:00:00Z"},
         "pay_as_you_go":{"available_amount_micro_usd":-2510000}}
        """), now: now)
        #expect(s.windows.map(\.isFiveHour) == [true, false])
        #expect(s.windows.map(\.isWeekly) == [false, true])
        #expect(s.windows.map(\.usedPercent) == [10.164691041666666, 13.250057826086955])
        #expect(s.windows[0].resetsAt == QuotaDates.iso("2027-01-15T10:43:32Z"))
        #expect(s.balances.map(\.value.zh) == ["-$2.51"])
        #expect(s.balanceAmounts?.map(\.value) == [Decimal(-251) / 100])
    }

    /// 样例取自官方客户端 cli/src/tui/app/usage.rs 的测试：没有订阅的也会带着窗口数据，按量付费只看余额，后付费和不认识的什么都不显示。
    @Test func onlySubscriptionsHaveWindows() throws {
        func reply(_ mode: String) -> Data { json(#"{"billing_mode":"\#(mode)","window_seconds":18000,"window_usage":{"usage_percent":40,"reset_at":null},"weekly_usage":{"usage_percent":50,"reset_at":null},"pay_as_you_go":{"available_amount_micro_usd":12345678}}"#) }
        #expect(try p.parse(reply("subscription_then_payasyougo"), now: now).windows.count == 2)
        let payg = try p.parse(reply("payasyougo"), now: now)
        #expect(payg.windows.isEmpty)
        #expect(payg.balances.map(\.value.zh) == ["$12.35"])
        for mode in ["postpaid_invoice", "something_new"] {
            #expect(throws: ProviderError.vendor(LocalizedMessage("provider.sakana.otherBilling", ["mode": mode]))) { try p.parse(reply(mode), now: now) }
        }
    }

    /// 官方客户端把缺的部分都当作未知。
    @Test func missingSectionsAreUnknown() throws {
        let s = try p.parse(json(#"{"billing_mode":"payasyougo","pay_as_you_go":{"available_amount_micro_usd":5000000}}"#), now: now)
        #expect(s.windows.isEmpty)
        #expect(s.balances.map(\.value.zh) == ["$5.00"])
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.sakana.noQuota"))) { try p.parse(json(#"{"window_usage":null,"weekly_usage":null}"#), now: now) }
    }
}

// MARK: - Command Code

/// 字段按官方 npm 包 command-code 1.100.3 的用法写；`monthlyCreditsGranted` 来自第三方样例。
@Suite struct CommandCodeParsing {
    let p = CommandCodeProvider()
    private let active = json(#"{"success":true,"data":{"status":"active","planId":"individual-pro-v1","currentPeriodEnd":"2027-02-01T00:00:00.000Z"}}"#)

    @Test func windowsMonthAndExtraCredits() throws {
        let s = try p.parse(credits: json("""
        {"credits":{"monthlyCredits":20,"monthlyCreditsGranted":80,"purchasedCredits":12.5,"freeCredits":3},
         "windowLimits":{"limited":true,"fiveHour":{"used":4,"cap":16,"resetAt":1800007200000},"weekly":{"used":40,"cap":40,"resetAt":"1800259200000"}}}
        """), subscription: active, now: now)
        #expect(s.windows.map(\.usedPercent) == [25, 100, 75]) // monthlyCredits 是剩下的
        #expect(s.windows.map(\.isFiveHour) == [true, false, false])
        #expect(s.windows.map(\.isWeekly) == [false, true, false])
        #expect(s.windows.map(\.resetsAt) == [now.addingTimeInterval(7200), now.addingTimeInterval(3 * 86400), QuotaDates.iso("2027-02-01T00:00:00Z")])
        #expect(s.balances.map(\.value.zh) == ["20 Credits", "$12.50", "$3.00"])
        #expect(s.balanceAmounts?.map(\.value) == [12.5, 3])
    }

    /// 没给每月总量就不画每月的环；只按量付费的没有窗口。
    @Test func unknownTotalsAndPayAsYouGoHaveNoRings() throws {
        let noTotal = try p.parse(credits: json(#"{"credits":{"monthlyCredits":20,"purchasedCredits":0},"windowLimits":{"limited":true,"fiveHour":{"used":0,"cap":16}}}"#), subscription: active, now: now)
        #expect(noTotal.windows.map(\.id) == ["5h"])
        #expect(noTotal.balances.map(\.value.zh) == ["20 Credits", "$0.00"])
        let payg = try p.parse(credits: json(#"{"credits":{"monthlyCredits":0,"purchasedCredits":9},"windowLimits":{"limited":false,"fiveHour":{"used":0,"cap":16}}}"#), subscription: json(#"{"success":true,"data":null}"#), now: now)
        #expect(payg.windows.isEmpty)
        #expect(payg.balances.map(\.value.zh) == ["$9.00"])
    }
}

// MARK: - 阿里云百炼

/// 样例按官方仓库 https://github.com/modelstudioai/cli 的 coding-plan-usage.test.ts 和 token-plan-usage.test.ts；出错的输出来自 bl 2.28.0 在空的主目录里运行。
@Suite struct BailianParsing {
    let p = BailianProvider()
    private func ok(_ text: String) -> CLIResult { CLIResult(stdout: json(text), stderr: Data(), exitCode: 0) }
    private func failed(_ code: Int32, _ message: String) -> CLIResult { CLIResult(stdout: Data(), stderr: json(#"{"error":{"code":\#(code),"message":"\#(message)"}}"#), exitCode: code) }
    private let coding = #"{"instanceType":"pro","per5Hour":{"usedQuota":38,"totalQuota":100,"percentage":0.38,"resetTime":1786000000000},"perWeek":{"usedQuota":1,"totalQuota":4,"percentage":0.25},"perBillMonth":{"totalQuota":100}}"#
    private let token = #"{"per5HourPercentage":0.43,"per5HourResetTime":1785868560000,"per1WeekPercentage":0.13,"per1WeekResetTime":1786417680000,"hasQuotaData":true}"#

    @Test func codingPlanOnly() throws {
        let s = try p.parse(coding: ok(coding), token: ok(#"{"hasQuotaData":false}"#), now: now)
        #expect(s.windows.map(\.label.zh) == ["5 小时", "每周"]) // 没有百分比的那一段不当作 0
        #expect(s.windows.map(\.usedPercent) == [38, 25])
        #expect(s.windows[0].isFiveHour && s.windows[1].isWeekly)
        #expect(s.windows[0].resetsAt == Date(timeIntervalSince1970: 1_786_000_000))
        #expect(s.plan == "Pro")
    }

    @Test func bothPlansAreTwoPools() throws {
        let s = try p.parse(coding: ok(coding), token: ok(token), now: now)
        guard case let .multiPool(pools, _) = s.windowLayout(at: .distantPast).mode else { Issue.record("没有分成两个池"); return }
        #expect(pools.map(\.displayPoolName.zh) == ["Coding Plan", "Token Plan"])
        #expect(pools[1].fiveHour?.usedPercent == 43 && pools[1].weekly?.usedPercent == 13)
    }

    @Test func oneFailingPlanLeavesTheOther() throws {
        let s = try p.parse(coding: failed(6, "socket closed"), token: ok(token), now: now)
        #expect(s.windows.count == 2)
        #expect(s.notes.map(\.zh) == ["Coding Plan 返回错误：socket closed"])
    }

    @Test func nothingToShowIsAnError() {
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.bailian.noPlan"))) { try p.parse(coding: ok("{}"), token: ok(#"{"hasQuotaData":false}"#), now: now) }
        #expect(throws: ProviderError.authExpired(LocalizedMessage("provider.cli.signedOut", ["provider": "bl", "command": "bl auth login --oauth"]))) {
            try p.parse(coding: failed(3, "No console access token found."), token: failed(3, "No console access token found."), now: now)
        }
    }
}

// MARK: - Qwen Cloud

/// 样例按官方仓库 https://github.com/QwenCloud/qwencloud-cli 的 tests/commands/subscription/status.test.ts；没登录的输出来自 1.10.0 在空的主目录里运行。
@Suite struct QwenCloudParsing {
    let p = QwenCloudProvider()
    private func reply(_ status: String, tiers: String = "[]", diagnostics: String = "[]") -> Data {
        json(#"{"product":"Token Plan","individual":{"edition":"individual","status":"\#(status)","name":"Lite","specCode":"lite","endAt":"2026-12-20T00:00:00.000Z","tiers":\#(tiers),"completeness":"complete","diagnostics":\#(diagnostics)},"diagnostics":[]}"#)
    }

    @Test func tiersAreWindows() throws {
        let s = try p.parse(reply("active", tiers: #"[{"tier":"lite","windowType":"monthly","usedPct":25,"remainingPct":75,"resetAt":null},{"tier":"lite","windowType":"weekly","usedPct":0,"remainingPct":100,"resetAt":"2026-12-01T00:00:00.000Z"}]"#), now: now)
        #expect(s.windows.map(\.label.zh) == ["每月", "每周"])
        #expect(s.windows.map(\.usedPercent) == [25, 0])
        #expect(s.windows.map(\.resetsAt) == [nil, QuotaDates.iso("2026-12-01T00:00:00Z")]) // 套餐到期时间不当作重置时间
        #expect(s.windows[1].isWeekly)
        #expect(s.plan == "Lite")
    }

    @Test func missingNumbersAreErrors() {
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.qwencloud.noPlan"))) { try p.parse(reply("not_subscribed"), now: now) }
        #expect(throws: ProviderError.vendor(LocalizedMessage("error.vendorReply", ["provider": "qwencloud", "reason": "The response could not be verified."]))) {
            try p.parse(reply("active", tiers: #"[{"tier":"lite","windowType":"weekly","usedPct":null,"remainingPct":null,"resetAt":null}]"#,
                              diagnostics: #"[{"api":"usage","errorCode":"PROTOCOL_ERROR","errorMessage":"The response could not be verified."}]"#), now: now)
        }
    }

    @Test func signedOutSaysWhatToRun() {
        let signedOut = CLIResult(stdout: Data(), stderr: json(#"{"error":{"code":"AUTH_REQUIRED","message":"Not authenticated. Run: qwencloud login","exit_code":2}}"#), exitCode: 2)
        #expect(p.failure(signedOut) == .authExpired(LocalizedMessage("provider.cli.signedOut", ["provider": "qwencloud", "command": "qwencloud login"])))
        let offline = CLIResult(stdout: Data(), stderr: json(#"{"error":{"code":"NETWORK_ERROR","message":"The service could not be reached.","exit_code":3}}"#), exitCode: 3)
        #expect(p.failure(offline) == .toolFailed(LocalizedMessage("error.vendorReply", ["provider": "qwencloud", "reason": "The service could not be reached."])))
    }
}

// MARK: - Grok CLI

/// 字段按官方开源代码 https://github.com/xai-org/grok-build 的 billing.rs 写；通知和没登录的回答来自 grok 1.0.116 在空的主目录里运行。
@Suite struct GrokCLIParsing {
    let p = GrokCLIProvider()
    private func reply(_ config: String, tier: String = #","subscription_tier":"SuperGrok""#) -> Data { json(#"{"jsonrpc":"2.0","id":2,"result":{"config":\#(config)\#(tier)}}"#) }

    @Test func weeklyQuotaAndMoney() throws {
        let s = try p.parse(reply(#"{"creditUsagePercent":37.5,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","start":"2027-01-11T00:00:00Z","end":"2027-01-18T00:00:00Z"},"prepaidBalance":{"val":1250},"onDemandCap":{"val":5000},"onDemandUsed":{}}"#), now: now)
        #expect(s.windows.map(\.usedPercent) == [37.5])
        #expect(s.windows[0].isWeekly)
        #expect(s.windows[0].resetsAt == QuotaDates.iso("2027-01-18T00:00:00Z"))
        #expect(s.balances.map(\.value.zh) == ["$12.50", "$0.00 / $50.00"])
        #expect(s.balanceAmounts?.map(\.value) == [12.5])
        #expect(s.plan == "SuperGrok")
    }

    /// 记账时余额是负数，官方客户端的测试写明 `-453` 是还剩 $4.53。存成负的，花费和充值会反过来。
    @Test func negativePrepaidIsWhatIsLeft() throws {
        let s = try p.parse(reply(#"{"creditUsagePercent":100,"prepaidBalance":{"val":-453}}"#), now: now)
        #expect(s.balances.map(\.value.zh) == ["$4.53"])
        #expect(s.balanceAmounts?.map(\.value) == [Decimal(453) / 100])
    }

    /// 上限是 0 就是没开按量付费，用没用过都不列，也不能单靠它就算查到了。
    @Test(arguments: ["{}", #"{"val":0}"#]) func zeroCapIsNotPayAsYouGo(cap: String) throws {
        #expect(try p.parse(reply(#"{"prepaidBalance":{"val":750},"onDemandCap":\#(cap),"onDemandUsed":{"val":50}}"#), now: now).balances.map(\.value.zh) == ["$7.50"])
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.cli.noQuota", ["provider": "Grok CLI"]))) { try p.parse(reply(#"{"onDemandCap":\#(cap),"onDemandUsed":\#(cap)}"#), now: now) }
    }

    /// 没给百分比是不知道，不能画成 0%。
    @Test func unknownIsNotZero() throws {
        let s = try p.parse(reply(#"{"currentPeriod":{"type":"USAGE_PERIOD_TYPE_MONTHLY"},"prepaidBalance":{},"onDemandCap":{},"onDemandUsed":{}}"#), now: now)
        #expect(s.windows.isEmpty)
        #expect(s.balances.map(\.value.zh) == ["$0.00"])
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.cli.noQuota", ["provider": "Grok CLI"]))) { try p.parse(reply("null", tier: ""), now: now) }
    }

    @Test func signedOutSaysWhatToRun() {
        #expect(throws: ProviderError.authExpired(LocalizedMessage("provider.cli.signedOut", ["provider": "grok", "command": "grok login"]))) {
            try p.parse(json(#"{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required","data":"Authentication required to fetch billing data"}}"#), now: now)
        }
    }

    /// 通知、它反过来发的请求、还没收全的行，都不算回答。
    @Test func waitsForTheWholeAnswer() {
        let progress = GrokCLIProvider.dialogue.progress
        let hello = json(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}"# + "\n"), noise = json(#"{"jsonrpc":"2.0","method":"_x.ai/mcp/servers_updated","params":{"mcpServers":[]}}"# + "\n" + #"{"jsonrpc":"2.0","id":2,"method":"fs/read_text_file","params":{}}"# + "\n")
        #expect(progress(0, Data()) == .waiting)
        #expect(progress(0, hello) == .next)
        #expect(progress(1, hello + noise) == .waiting)
        #expect(progress(1, hello + noise + reply("{}").dropLast(3)) == .waiting)
        #expect(progress(1, hello + noise + reply("{}")) == .next)
    }
}

// MARK: - Qoder

/// 字段按官方 SDK（npm 包 @qoder-ai/qoder-agent-sdk 1.0.63）的类型定义写，官方没有给数值样例；没登录的输出来自 qodercli 1.2.6 在空的主目录里运行。
@Suite struct QoderParsing {
    let p = QoderProvider()
    private func reply(_ content: String) -> Data { json(#"{"type":"control_response","response":{"subtype":"success","request_id":"2","response":\#(content)}}"#) }

    @Test func percentComesFromWhatIsLeft() throws {
        let (s, user) = try p.parse(reply(#"{"usage":{"userId":"u-1","userType":"pro","totalUsagePercentage":12,"expiresAt":1800259200000,"userQuota":{"total":2000,"used":500,"remaining":1500,"percentage":0.25,"unit":"credits"},"addOnQuota":{"total":1000,"used":1.5,"remaining":998.5,"percentage":0.15,"unit":"credits"},"orgResourcePackage":{"cap":0,"used":0,"remaining":0,"available":false},"dedicatedResourcePackages":[{"id":"a","name":"Event","total":10,"used":5,"remaining":5,"available":true}]}}"#), now: now)
        #expect(user == "u-1")
        #expect(s.windows.map(\.label.zh) == ["套餐额度"]) // 总量是 0 的不算，加量包这类一次买断的不画环
        #expect(s.windows.map(\.usedPercent) == [25])
        #expect(s.windows.allSatisfy { $0.resetsAt == nil })
        #expect(s.quotaBalances?.map(\.value) == [1500, 998.5, 5])
        #expect(s.quotaBalances?.first?.expiresAt == QuotaDates.epochMillis(1800259200000))
        #expect(s.balances.map(\.value.zh) == ["500 / 2,000 Credits", "1.5 / 1,000 Credits", "5 / 10 Credits"])
    }

    /// 服务器没给已用量时 CLI 补成 0，剩余量还是对的：不能把用完的显示成没用过。
    @Test func missingUsedIsNotUnused() throws {
        let s = try p.parse(reply(#"{"usage":{"userId":"u","userQuota":{"total":2000,"used":0,"remaining":200,"percentage":90}}}"#), now: now).0
        #expect(s.windows.map(\.usedPercent) == [90])
        #expect(s.balances.map(\.value.zh) == ["1,800 / 2,000 Credits"])
    }

    /// 团队的点数是共用的，个人上限没到也可能已经用完。
    @Test(arguments: [("50", "true", 300 / 350.0 * 100, "300 / 350 Credits"), ("0", "false", 100, "300 / 300 Credits"), ("50", "false", 100, "300 / 300 Credits")])
    func teamPackageFollowsWhatTheTeamHasLeft(remaining: String, available: String, used: Double, text: String) throws {
        let s = try p.parse(reply(#"{"usage":{"userId":"u","orgResourcePackage":{"cap":1000,"used":300,"remaining":\#(remaining),"available":\#(available)}}}"#), now: now).0
        #expect(s.windows.map(\.usedPercent) == [used])
        #expect(s.balances.map(\.value.zh) == [text])
    }

    @Test func everyDedicatedPackageIsListed() throws {
        func package(_ name: String, _ remaining: Int) -> String { #"{"id":"\#(name)\#(remaining)","name":"\#(name)","total":200,"used":\#(200 - remaining),"remaining":\#(remaining),"available":true}"# }
        let s = try p.parse(reply(#"{"usage":{"userId":"u","dedicatedResourcePackages":[\#([package("Pack", 180), package("Pack", 80), package("", 10), package("", 20), package("Event", 30)].joined(separator: ","))]}}"#), now: now).0
        #expect(s.balances.map(\.label.zh) == ["Pack 1 已用", "Pack 2 已用", "专用资源包 3 已用", "专用资源包 4 已用", "Event 已用"])
    }

    /// 查不到时不能显示 0；只有本次会话的 Credits 也不算额度。
    @Test func unavailableIsAnError() {
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.cli.noQuota", ["provider": "Qoder"]))) { try p.parse(reply(#"{"usage":null,"session":{"total_credits":0,"model_usage":{}}}"#), now: now) }
        for failed in [reply(#"{"usage":null,"usage_error":"service unavailable"}"#), json(#"{"type":"control_response","response":{"subtype":"error","request_id":"2","error":"service unavailable"}}"#)] {
            #expect(throws: ProviderError.toolFailed(LocalizedMessage("error.vendorReply", ["provider": "Qoder", "reason": "service unavailable"]))) { try p.parse(failed, now: now) }
        }
        #expect(p.failure(stopped: CLIResult(stdout: Data(), stderr: json("Not logged in · Please run /login\n"), exitCode: 1))
            == .authExpired(LocalizedMessage("provider.cli.signedOut", ["provider": "qodercli", "command": "qodercli login"])))
    }

    @Test func waitsForItsOwnAnswer() {
        let progress = QoderProvider.dialogue.progress
        let hello = json(#"{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{"commands":[]}}}"# + "\n"), noise = json(#"{"type":"control_request","request_id":"2","request":{"subtype":"can_use_tool"}}"# + "\n")
        #expect(progress(0, hello.dropLast(5)) == .waiting)
        #expect(progress(0, hello) == .next)
        #expect(progress(1, hello + noise) == .waiting)
        #expect(progress(1, hello + noise + reply("{}")) == .next)
    }
}

// MARK: - Muse Code

/// 额度样例来自第三方 CodexBar，官方没有写 `--json` 的格式；帮助和没登录的输出来自官方 Muse Code 1.5.5。
@Suite struct MuseParsing {
    let p = MuseProvider()
    private func ok(_ text: String) -> CLIResult { CLIResult(stdout: json(text), stderr: Data(), exitCode: 0) }

    @Test func fiveHourAndWeekly() throws {
        let s = try p.parse(ok(#"{"schemaVersion":1,"allowance":{"tier":"Muse Code Max Usage","window":{"usedPercent":17.25,"resetsAtMs":1796452519000},"weekly":{"usedPercent":90,"resetsAtMs":1796601600000}},"reason":null,"hint":null}"#), now: now)
        #expect(s.windows.map(\.usedPercent) == [17.25, 90])
        #expect(s.windows[0].isFiveHour && s.windows[1].isWeekly)
        #expect(s.windows[0].resetsAt == Date(timeIntervalSince1970: 1_796_452_519))
        #expect(s.plan == "Muse Code Max Usage")
    }

    @Test func missingAllowanceIsNotZero() {
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.muse.noAllowance", ["reason": "no_allowance"]))) { try p.parse(ok(#"{"schemaVersion":1,"allowance":null,"reason":"no_allowance","hint":null}"#), now: now) }
        #expect { try p.parse(ok(#"{"schemaVersion":2,"allowance":{"window":{"used":17}}}"#), now: now) } throws: { if case .responseChanged = $0 as? ProviderError { true } else { false } }
        #expect(throws: ProviderError.authExpired(LocalizedMessage("provider.cli.signedOut", ["provider": "muse", "command": "muse login"]))) {
            try p.parse(CLIResult(stdout: Data(), stderr: json("muse usage: not logged in: run `muse login` first\n"), exitCode: 1), now: now)
        }
    }

    /// 旧版会把不认识的 usage 当成提问，所以只看命令列表里有没有它。
    @Test func oldVersionsAreNeverAsked() {
        #expect(MuseProvider.hasUsageCommand("Commands:\n  logout           Remove stored provider credentials\n  usage            Show your subscription allowance\n  init             Scaffold agent config in this workspace\n"))
        #expect(!MuseProvider.hasUsageCommand("Usage: muse [OPTIONS] [PROMPT]\n\nCommands:\n  login            Log in to a provider\n\nOptions:\n  --stats          Print token usage summary\n"))
    }
}

// MARK: - OpenAI API

/// 字段按官方接口文档写：https://developers.openai.com/api/reference/resources/admin/subresources/organization/subresources/usage/methods/costs/index.md
@Suite struct OpenAIAPIParsing {
    let p = OpenAIAPIProvider()

    @Test func everyDayOnEveryPageIsAdded() throws {
        let first = try p.parsePage(json(#"{"object":"page","data":[{"object":"bucket","start_time":1,"end_time":2,"results":[{"object":"organization.costs.result","amount":{"value":12.5,"currency":"usd"},"line_item":null}]},{"object":"bucket","start_time":2,"end_time":3,"results":[]}],"has_more":true,"next_page":"page_2"}"#))
        let last = try p.parsePage(json(#"{"object":"page","data":[{"object":"bucket","start_time":3,"end_time":4,"results":[{"amount":{"value":0.06,"currency":"usd"}},{"amount":{"value":1000,"currency":"usd"}}]}],"has_more":false,"next_page":null}"#))
        #expect(first.next_page == "page_2" && last.next_page == nil)
        let s = p.snapshot([first, last], month: QuotaDates.iso("2026-12-31T23:58:00Z")!)
        #expect(s.balances.map(\.label.zh) == ["2026 年 12 月已花"])
        #expect(s.balances.map(\.value.zh) == ["$1,012.56"])
        #expect(s.balances[0].detail?.zh == "按 UTC 月份，不含余额")
        #expect(s.windows.isEmpty && s.balanceAmounts == nil) // 花费会一直涨，记进余额走势会算错
    }

    @Test func monthStartsInUTC() {
        #expect(QuotaDates.utcMonthStart(QuotaDates.iso("2026-12-31T20:00:00-08:00")!) == QuotaDates.iso("2027-01-01T00:00:00Z"))
        #expect(QuotaDates.utcMonthStart(QuotaDates.iso("2027-01-01T07:59:00+08:00")!) == QuotaDates.iso("2026-12-01T00:00:00Z"))
    }
}

// MARK: - Claude API

/// 样例按官方文档写：https://platform.claude.com/docs/en/api/beta/organization/analytics/cost/list.md
@Suite struct ClaudeAPIParsing {
    let p = ClaudeAPIProvider()

    @Test func amountIsInCents() throws {
        let s = try p.parse(json(#"{"data":[{"cost":{"amount":"41280.000000","currency":"USD","list_amount":"45000.000000","requests":1520},"starting_at":"2026-12-01T00:00:00Z","ending_at":"2026-12-26T09:00:00Z"}],"data_refreshed_at":"2026-12-26T08:02:11Z","has_more":false,"next_page":null}"#), month: QuotaDates.iso("2026-12-31T23:58:00Z")!)
        #expect(s.balances.map(\.label.zh) == ["2026 年 12 月已花"])
        #expect(s.balances.map(\.value.zh) == ["$412.80"])
        #expect(s.notes.map(\.zh) == ["官方数据最多延迟 24 小时，之后还可能调整"])
        #expect(s.windows.isEmpty && s.balanceAmounts == nil)
    }

    /// 没有数据的两种情况：官方还没更新到本月，不能写 $0；更新过了，就是真的没花。
    @Test func notReadyIsNotZero() throws {
        #expect(throws: ProviderError.vendor(LocalizedMessage("provider.claudeapi.notReady"))) { try p.parse(json(#"{"data":[],"data_refreshed_at":null,"has_more":false,"next_page":null}"#), month: now) }
        #expect(try p.parse(json(#"{"data":[],"data_refreshed_at":"2026-12-26T08:02:11Z","has_more":false,"next_page":null}"#), month: now).balances.map(\.value.zh) == ["$0.00"])
    }
}

// MARK: - 登录所在目录

@Suite struct LoginDirectoryTests {
    /// 条目名用 Claude Code 2.1 实测过：设置 `CLAUDE_CONFIG_DIR` 后看它向 `security` 查询哪一条。
    @Test func claudeKeychainItemDependsOnTheDirectory() {
        #expect(ClaudeProvider.keychainService(ClaudeProvider.defaultRoot) == "Claude Code-credentials")
        #expect(ClaudeProvider.keychainService("/private/tmp/pb-hash-spike/cfgB") == "Claude Code-credentials-9461a8b5")
        #expect(ClaudeProvider.keychainService("/private/tmp/pb-hash-spike/cfg A") == "Claude Code-credentials-19cb31e2")
    }

    /// 授权说明里写的就是实际要读的位置。
    @Test(arguments: [("claude", "/work/.claude/.credentials.json"), ("codex", "/work/.claude/auth.json")]) func consentNamesTheChosenDirectory(id: String, path: String) throws {
        guard case let .localCredential(disclosures) = try #require(ProviderRegistry.provider(id)).descriptor.access else {
            Issue.record("expected a local login")
            return
        }
        let titles = disclosures("/work/.claude").map { $0.title.text(in: "en-US") }
        #expect(titles[0] == "Read \(path)")
        if id == "claude" { #expect(titles[1].contains(ClaudeProvider.keychainService("/work/.claude"))) }
    }

    /// 额度和用量日志必须读同一个 Codex 目录。
    @Test(arguments: [([:], "/home/me/.codex"), (["CODEX_HOME": ""], "/home/me/.codex"), (["CODEX_HOME": "/data/codex/"], "/data/codex")])
    func codexHomeAppliesToQuotaAndLogs(environment: [String: String], root: String) throws {
        let home = URL(filePath: "/home/me")
        #expect(CodexProvider.defaultRoot(home: home, environment: environment) == root)
        #expect(try #require(UsageSource.builtIn(home: home, environment: environment).first { $0.kind == .codex }).root == root)
    }

    /// 换目录就是换账号：旧账号的额度和重置卡不能留在新账号名下。
    @MainActor @Test func changingTheDirectoryDropsTheOldSnapshot() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "pb-root-\(UUID().uuidString)")
        let store = QuotaStore(defaults: try #require(UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")), directory: dir)
        var source = QuotaSource(id: UUID(), providerID: "codex", options: [:], root: dir.path + "/a", addedAt: now)
        try store.add(source, secret: nil, snapshot: ProviderSnapshot(plan: "PLUS", fetchedAt: now))
        source.nickname = "Work"
        try store.update(source, secret: nil)
        #expect(store.states[source.id]?.snapshot != nil)
        source.root = dir.path + "/b"
        try store.update(source, secret: nil)
        #expect(store.states[source.id]?.snapshot == nil)
    }

    @Test func toolIsFoundOnPathAfterTheUsualPlaces() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "pb-path-\(UUID().uuidString)")
        for folder in ["usual", "extra"] {
            try FileManager.default.createDirectory(at: dir.appending(path: folder), withIntermediateDirectories: true)
            try Data().write(to: dir.appending(path: "\(folder)/pbtool"))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appending(path: "\(folder)/pbtool").path)
        }
        let path = "/nowhere:\(dir.path)/extra"
        #expect(CLIRunner.findTool(custom: nil, candidates: ["\(dir.path)/missing/pbtool"], path: path) == "\(dir.path)/extra/pbtool")
        #expect(CLIRunner.findTool(custom: nil, candidates: ["\(dir.path)/usual/pbtool"], path: path) == "\(dir.path)/usual/pbtool")
        #expect(CLIRunner.findTool(custom: nil, candidates: ["\(dir.path)/missing/pbtool"], path: nil) == nil)
    }
}

// MARK: - 搜索厂商

/// 花费类来源：只有某个月已花多少，不能当成余额，也不参与剩余、提醒和走势。
@MainActor @Suite struct SpendingKindTests {
    private struct Stub: QuotaProvider {
        let descriptor = ProviderDescriptor(id: "stub", name: "Stub", brandID: "claude", kind: .spending, category: .modelAPI, summary: .verbatim(""),
                                            access: .apiKey(fieldLabel: .verbatim(""), placeholder: "", helpURL: nil), regions: [], options: [], toolCandidates: [], keywords: [])
        func fetch(_: ProviderContext) async throws -> ProviderSnapshot { ProviderSnapshot(fetchedAt: now) }
    }

    @Test func staysOutOfQuotasAndBalances() {
        var snapshot = ProviderSnapshot(fetchedAt: now)
        snapshot.balances = [Balance(label: LocalizedMessage("provider.spending.month", ["year": 2026, "month": 12]), value: .verbatim("$12.34"), detail: LocalizedMessage("provider.spending.utcMonth"))]
        let entry = QuotaStore.Entry(source: QuotaSource(id: UUID(), providerID: "stub", options: [:], addedAt: now), provider: Stub(), state: .init(snapshot: snapshot), effectiveRefreshMinutes: 2)
        #expect(entry.kind == .spending)
        #expect(entry.tightestRemaining(at: now) == nil)
        #expect(snapshot.readings.isEmpty)
    }
}

@MainActor @Suite struct ProviderSearchTests {
    @Test(arguments: [
        ("", 28), ("  ", 28), ("claude", 2), ("CLAUDE", 2), ("ｃｌａｕｄｅ", 2), ("anthropic", 2), ("chatgpt", 1), ("gemini", 1), ("cursor", 1), ("grok build", 1), ("opencode go", 1), ("豆包", 1),
        ("智谱", 1), ("z.ai", 1), ("grok cursor", 1), ("claude openai", 0), ("nothing", 0), ("moonshot", 2), ("月之暗面", 2), ("开放平台", 1), ("droid", 1), ("阶跃", 1), ("github", 1), ("copilot", 1), ("claude api", 1), ("openai api", 1), ("muse", 1), ("qoder", 1), ("supergrok", 1), ("千问", 1), ("百炼", 1), ("token plan", 2), ("command code", 1), ("sakana", 1), ("xai", 3), ("mistral", 1),
    ])
    func findsProvidersByNameAndAlias(query: String, count: Int) {
        #expect(ProviderRegistry.all.filter { $0.descriptor.matches(query) }.count == count, "\(query)")
    }

    /// 填 key 的来源都要在输入框下面写明 key 发往哪里。
    @Test func everyKeySourceNamesItsHost() {
        for descriptor in ProviderRegistry.all.map(\.descriptor) {
            if case .apiKey = descriptor.access { #expect(descriptor.apiHost != nil || !descriptor.regions.isEmpty, "\(descriptor.id)") }
        }
    }
}
