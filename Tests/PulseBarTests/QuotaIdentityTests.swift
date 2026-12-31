import AppKit
import SwiftUI
import Testing
@testable import PulseBar

/// 状态栏上每个数属于哪个账号、哪台电脑、哪个窗口：不能张冠李戴。
@MainActor @Suite struct QuotaIdentityTests {
    private let defaults = UserDefaults(suiteName: "pb-test-\(UUID().uuidString)")!
    private let home = FileManager.default.temporaryDirectory.appending(path: "pb-identity-\(UUID().uuidString)")
    private let now = Date()

    private func window(_ id: String, _ label: String, _ used: Double, resetsIn: TimeInterval = 7200) -> QuotaWindow {
        QuotaWindow(id: id, label: LocalizedMessage("window.\(label)"), usedPercent: used, resetsAt: now + resetsIn, duration: label == "weekly" ? 604_800 : 18_000)
    }

    private struct Local {
        var id = UUID()
        var provider = "codex"
        var name: String?
        var account: String?
        var plan: String?
        var error: String?
        var failure = SyncState.Failure.network
        var age: TimeInterval = 60
        var windows: [QuotaWindow]
    }

    /// 写好缓存再打开，和重启应用一样；不发请求，不读登录。
    private func open(_ locals: [Local], remotes: [SyncDevice] = []) throws -> AppState {
        var states: [UUID: QuotaStore.SourceState] = [:]
        for local in locals {
            var snapshot = ProviderSnapshot(plan: local.plan, windows: local.windows, fetchedAt: now - local.age)
            snapshot.accountKey = local.account
            states[local.id] = .init(snapshot: snapshot, error: local.error.map { .verbatim($0) }, failure: local.error == nil ? nil : local.failure, lastAttempt: now)
        }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(locals.map { QuotaSource(id: $0.id, providerID: $0.provider, nickname: $0.name, options: [:], addedAt: now) }).write(to: home.appending(path: "quota-sources.json"))
        try encoder.encode(states).write(to: home.appending(path: "quota-cache.json"))
        defaults.set(!remotes.isEmpty, forKey: "pb.sync.enabled")
        defaults.set("Mac", forKey: "pb.sync.name")
        let store = QuotaStore(defaults: defaults, directory: home), usage = home.appending(path: "usage.sqlite")
        let center = SyncCenter(me: String(repeating: "a", count: 32), defaults: defaults, usageURL: usage, devicesURL: home.appending(path: "devices.sqlite"), history: store.historyStore, discovers: false)
        let state = AppState(defaults: defaults, quotaStore: store, usageSources: UsageSourceConfig(), usageDatabaseURL: usage, sync: center)
        receive(remotes, in: state)
        return state
    }

    private func receive(_ devices: [SyncDevice], in state: AppState) {
        if state.sync.isOn { state.sync.show((devices, [:]), hasNews: false) }
    }

    private func remote(_ letter: String, account: String, remaining: Double, age: TimeInterval = 10, error: SyncState.Failure? = nil, title: String? = "Office") -> SyncDevice {
        var snapshot = ProviderSnapshot(fetchedAt: now - age)
        snapshot.windows = [window("secondary", "weekly", 100 - remaining)]
        let source = SyncState.Source(ref: "stable", provider: "codex", site: "", account: account, title: title, links: [], error: error, snapshot: .init(snapshot))
        return SyncDevice(id: String(repeating: letter, count: 32), name: "Desk \(letter)", os: "windows", app: "1", syncedAt: now - 2, clockOffset: 0, state: SyncState(scannedAt: nil, sources: [source], usage: []))
    }

    private func slots(_ state: AppState, size: Int = 3) -> [String] {
        state.quotaSlots(at: now, size: size, start: 0).shown.map { slot in
            "\(slot.entry?.title ?? "-") " + (slot.problem.map { "\($0)" } ?? slot.reading.map { "\($0.state) \(Int($0.remaining ?? -1))" } ?? "-")
        }
    }

    // MARK: 账号

    /// 本机没有这个账号：同一台电脑的同一个来源换了登录，不能拿新账号的数顶替。
    @Test func aRemotePinNoticesAnotherAccount() throws {
        let state = try open([], remotes: [remote("c", account: "A", remaining: 3)]), entry = try #require(state.entries.first)
        state.pin(entry.historyWindows[0], of: entry)
        #expect(slots(state) == ["Office current 3"])
        receive([remote("c", account: "B", remaining: 84)], in: state)
        #expect(slots(state) == ["Office accountChanged"])
        receive([remote("c", account: "A", remaining: 5)], in: state) // 换回来，还是它
        #expect(slots(state) == ["Office current 5"])
    }

    /// 几台都登录着这个账号：结果换成另一台的不算换账号；固定的那台自己换了才算。
    @Test func aPinFollowsItsOwnMember() throws {
        let state = try open([], remotes: [remote("b", account: "A", remaining: 9, age: 10), remote("c", account: "A", remaining: 8, age: 90)])
        let entry = try #require(state.entries.first)
        state.pin(entry.historyWindows[0], of: entry)
        #expect(slots(state) == ["Office current 9"])
        receive([remote("b", account: "A", remaining: 9, age: 200), remote("c", account: "A", remaining: 7, age: 5)], in: state)
        #expect(slots(state) == ["Office current 7"])
        receive([remote("b", account: "B", remaining: 60), remote("c", account: "A", remaining: 7, age: 5)], in: state)
        #expect(slots(state) == ["Office accountChanged", "Office current 7"]) // 后一格是还登录着原账号的那台，自动挑的
    }

    // MARK: 结果和错误来自同一处

    @Test func anotherMachinesFailureDoesNotSpoilTheResult() throws {
        let work = Local(name: "Work", windows: [window("primary", "fiveHour", 70)])
        let good = try open([work], remotes: [remote("b", account: "P", remaining: 7, age: 160, error: .network), remote("c", account: "P", remaining: 3)])
        #expect(slots(good, size: 1) == ["Office current 3"])
        // 反过来：给出结果的那台自己失败了，才是上次的。
        receive([remote("b", account: "P", remaining: 7, age: 160), remote("c", account: "P", remaining: 3, error: .network)], in: good)
        #expect(slots(good, size: 2) == ["Work current 30", "Office lastKnown 3"])
    }

    /// 本机两个来源登录同一个账号，也按给出结果的那个算。
    @Test func aLocalTwinsFailureDoesNotSpoilTheResult() throws {
        let failed = Local(name: "Old", account: "P", error: "HTTP 503", age: 160, windows: [window("secondary", "weekly", 93)])
        let fresh = Local(name: "New", account: "P", age: 10, windows: [window("secondary", "weekly", 97)])
        let state = try open([failed, fresh], remotes: [remote("b", account: "Q", remaining: 50)])
        #expect(slots(state, size: 1).first?.hasSuffix("current 3") == true)
    }

    /// 同一账号两份结果，用的是较新的那份：数值、时间、有没有效、为什么失败，都是它自己的。A 总排在前面。
    @Test func everythingFollowsTheResult() throws {
        func a(_ remaining: Double, age: TimeInterval, error: String? = nil) -> Local { Local(account: "P", error: error, age: age, windows: [window("secondary", "weekly", 100 - remaining)]) }
        func check(_ state: AppState, _ remaining: Double, age: TimeInterval, _ failure: SyncState.Failure?, others: Int, card: SyncState.Failure?, line: Int = #line) throws {
            let location = SourceLocation(fileID: #fileID, filePath: #filePath, line: line, column: 1)
            let entry = try #require(state.entries.first), reading = try #require(entry.tightestReading(at: now))
            #expect(state.entries.count == 1, sourceLocation: location)
            #expect(reading.window.remainingPercent == remaining && abs(reading.readAt.timeIntervalSince(now - age)) < 1.5, sourceLocation: location)
            #expect(reading.state == (failure == nil ? .current : .lastKnown), sourceLocation: location)
            #expect(entry.readingFailure == failure && (entry.readingProblem == nil) == (failure == nil), sourceLocation: location)
            #expect((entry.state.error == nil ? nil : entry.state.failure) == card, sourceLocation: location)
            #expect(entry.merged?.otherProblems.count == others, sourceLocation: location)
        }
        let other = remote("d", account: "elsewhere", remaining: 50) // 只为打开同步
        func local(_ sources: [Local]) throws -> AppState {
            let state = try open(sources, remotes: [other])
            state.sync.show(([], [:]), hasNews: false)
            return state
        }
        // 同机：B 较新，后来登录失效。
        var b = a(3, age: 75, error: "expired")
        b.failure = .auth
        let expired = try local([a(30, age: 150), b])
        try check(expired, 3, age: 75, .auth, others: 0, card: .auth)
        #expect(expired.entries[0].merged?.problemSource == b.id) // “去处理”打开的是出错的那个
        // 反过来：较新的正常，排第一的失败了。
        try check(try local([a(3, age: 150, error: "HTTP 503"), a(30, age: 75)]), 30, age: 75, nil, others: 1, card: nil)
        // 都失败：各是各的，显示的是较新那份的。
        try check(try local([a(30, age: 150, error: "HTTP 503"), b]), 3, age: 75, .auth, others: 1, card: .auth)
        // 本机加远端，两个方向。
        try check(try open([a(30, age: 150)], remotes: [remote("b", account: "P", remaining: 3, age: 75, error: .auth)]), 3, age: 75, .auth, others: 0, card: nil)
        try check(try open([a(3, age: 150, error: "HTTP 503")], remotes: [remote("b", account: "P", remaining: 30, age: 75)]), 30, age: 75, nil, others: 0, card: nil)
        try check(try open([b], remotes: [remote("b", account: "P", remaining: 30, age: 150)]), 3, age: 75, .auth, others: 0, card: .auth)
        try check(try open([a(30, age: 75)], remotes: [remote("b", account: "P", remaining: 3, age: 150, error: .auth)]), 30, age: 75, nil, others: 1, card: nil)
        try check(try open([a(30, age: 150, error: "HTTP 503")], remotes: [remote("b", account: "P", remaining: 3, age: 75, error: .auth)]), 3, age: 75, .auth, others: 0, card: nil)
    }

    /// 详情页和磁贴看的是同一份读数：给出结果的那台失效了，画面要变；恢复了就和原来一样。
    @Test func theDetailPageFollowsTheResult() throws {
        let fine = Local(account: "P", age: 150, windows: [window("secondary", "weekly", 70)])
        var failed = fine
        failed.error = "HTTP 503"
        func far(_ error: SyncState.Failure?) -> SyncDevice { remote("c", account: "P", remaining: 3, age: 75, error: error) }
        func page(_ state: AppState) throws -> Data {
            let view = NSHostingView(rootView: QuotasTabView(state: state, selectedID: state.entries[0].id).frame(width: 408, height: 300, alignment: .top))
            view.frame = NSRect(x: 0, y: 0, width: 408, height: 300)
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            return try #require(image.tiffRepresentation)
        }
        for local in [fine, failed] { // 本机也失败时，不能只写本机的原因
            let state = try open([local], remotes: [far(nil)]), good = try page(state)
            #expect(try page(state) == good) // 画两次相同，下面的不同才算数
            receive([far(.auth)], in: state)
            #expect(try page(state) != good)
            receive([far(nil)], in: state)
            #expect(try page(state) == good)
        }
    }

    // MARK: 窗口编号变了

    /// Codex 的 `primary` 原来是每周，后来变成 5 小时、每周挪到 `secondary`。
    @Test func aWindowThatMovedDoesNotBlockTheNewOne() throws {
        var work = Local(name: "Work", account: "A", windows: [window("primary", "weekly", 41)])
        let before = try open([work]), old = try #require(before.entries.first)
        before.pin(old.historyWindows[0], of: old)
        work.windows = [window("primary", "fiveHour", 70), window("secondary", "weekly", 32)]
        let state = try open([work]), entry = try #require(state.entries.first)
        #expect(slots(state) == ["Work current 68"])
        state.pin(entry.historyWindows[1], of: entry) // 每周已经固定了
        #expect(slots(state) == ["Work current 68"])
        state.pin(entry.historyWindows[0], of: entry)
        #expect(slots(state) == ["Work current 68", "Work current 30"])
        #expect(Set(state.statusBarPins.map(\.id)).count == 2)

        let reopened = try open([work])
        #expect(slots(reopened) == ["Work current 68", "Work current 30"])
        let week = reopened.statusBarPins[0].id
        reopened.statusBarPins.removeAll { $0.id == week }
        #expect(slots(try open([work])) == ["Work current 30"])
    }

    // MARK: 重名

    /// 两个没起名字的同套餐账号：固定的注记、悬停和设置里都分得清，而且不带账号、目录。
    @Test func unnamedTwinsAreTold() throws {
        var twins = [("one", 32.0), ("two", 57)].map { Local(account: $0.0, plan: "PLUS", windows: [window("secondary", "weekly", $0.1)]) }
        let state = try open(twins)
        for entry in state.entries { state.pin(entry.historyWindows[0], of: entry) }
        func texts(_ state: AppState) -> [String] {
            state.pinnedSlots(at: now).flatMap { slot -> [String] in
                guard case let .quota(_, _, note, _) = slot.segment(at: now, among: state.statusBarPins) else { return [] }
                return [note!, slot.title]
            }
        }
        let first = texts(state)
        #expect(Set(first).count == 4)
        #expect(!first.joined().contains("one") && !first.joined().contains("two"))
        #expect(texts(try open(twins)) == first) // 重启不变
        // 起了名字就用名字，另一个也不用再编号。
        twins[0].name = "Home"
        let named = try open(twins), week = LocalizedMessage("window.weekly")
        #expect(Set(texts(named).filter { $0.contains(week.text) }) == Set(["Home", "Codex"].map { t("quota.tightestWindow", ["source": $0, "window": week]) }))
    }

    // MARK: 磁贴

    /// 过了重置时间的 3% 是上一个周期的，不告急；同一张卡上别的窗口真的低，照样告急。
    @Test func aPastResetIsNotUrgent() throws {
        func entry(_ windows: [QuotaWindow], error: String? = nil) throws -> QuotaStore.Entry { try #require(try open([Local(error: error, windows: windows)]).entries.first) }
        let over = window("weekly", "weekly", 97, resetsIn: -60)
        #expect(try entry([over]).status(at: now) == nil)
        #expect(try entry([over, window("5h", "fiveHour", 20)]).status(at: now) == .good)
        let mixed = try entry([over, window("5h", "fiveHour", 88)])
        #expect(mixed.status(at: now) == .serious)
        #expect(mixed.tightestRemaining(at: now) == 12)
        #expect(over.percentText(at: now) == "—" && over.status(at: now) == nil)
        #expect(try entry([window("weekly", "weekly", 97)]).status(at: now) == .critical)
        #expect(try entry([window("weekly", "weekly", 97)], error: "HTTP 503").status(at: now) == nil)
    }

    /// 窗口多时只画 3 个环、写 1 个附加项：过期的不能占掉真实低额的位置。
    @Test func aPastResetDoesNotHideARealShortage() {
        let windows = (0..<5).map { QuotaWindow(id: "w\($0)", label: .verbatim("w\($0)"), usedPercent: $0 == 4 ? 90 : 99, resetsAt: now + ($0 == 4 ? 60 : -60), duration: 86400) }
        let layout = ProviderSnapshot(windows: windows, fetchedAt: now).windowLayout(at: now)
        #expect(layout.ringWindows.contains { $0.id == "w4" })
        guard case let .list(_, extras) = layout.mode else { Issue.record("应该是列表"); return }
        #expect(extras.first?.id == "w4")
    }

    // MARK: 称呼

    /// 编号给过就不换：删掉第一个，再加一个新的，剩下的还是 2 号；别人起过的名字不占用。
    @Test func numbersStay() {
        func entry(_ id: UUID, _ name: String? = nil) -> QuotaStore.Entry {
            QuotaStore.Entry(source: QuotaSource(id: id, providerID: "codex", nickname: name, options: [:], addedAt: now), provider: ProviderRegistry.provider("codex")!, state: .init(), effectiveRefreshMinutes: 2)
        }
        let ids = (0..<4).map { _ in UUID() }
        var names = QuotaNames()
        #expect(names.names(for: [entry(ids[1]), entry(ids[0])], order: ids).mapValues(\.number) == [ids[0]: 1, ids[1]: 2])
        #expect(names.names(for: [entry(ids[1])], order: ids).isEmpty)
        #expect(names.names(for: [entry(ids[2]), entry(ids[1]), entry(ids[3], "Codex 3")], order: ids).mapValues(\.number) == [ids[1]: 2, ids[2]: 4])
    }

    /// 先有编号，后来有人起了一样的名字：昵称照用，只换撞上的那个编号，以后不再变；同步出去的还是原名。
    @Test func aNicknameTakesTheNumbersPlace() throws {
        var locals = [("one", 65.0), ("two", 14), ("three", 41)].map { Local(account: $0.0, plan: "PLUS", windows: [window("secondary", "weekly", 100 - $0.1)]) }
        func names(_ state: AppState) -> [String] { locals.compactMap { local in state.entries.first { $0.id == local.id }?.name } }
        func check(_ state: AppState, _ expected: [String]) {
            #expect(names(state) == expected)
            let slots = state.pinnedSlots(at: now), notes = slots.compactMap { slot -> String? in
                if case let .quota(_, _, note, _) = slot.segment(at: now, among: state.statusBarPins) { note } else { nil }
            }
            #expect(Set(notes).count == slots.count && Set(slots.map(\.title)).count == slots.count)
            for slot in slots { // 每格还是原来那个账号
                let used = locals.first { $0.id == slot.pin?.source }?.windows[0].usedPercent
                #expect(slot.problem == nil && slot.reading?.window.usedPercent == used)
            }
        }
        let third = locals.removeLast(), before = try open(locals)
        for entry in before.entries { before.pin(entry.historyWindows[0], of: entry) }
        check(before, ["Codex 1", "Codex 2"])
        locals.append(third)
        locals[2].name = "Codex 1"
        let added = try open(locals)
        let entry = try #require(added.entries.first { $0.id == third.id })
        added.pin(entry.historyWindows[0], of: entry)
        check(added, ["Codex 3", "Codex 2", "Codex 1"])
        #expect(added.quotaStore.sources.map(\.nickname) == [nil, nil, "Codex 1"])
        locals[2].name = "Codex 2" // 改名又撞上另一个
        let renamed = try open(locals)
        check(renamed, ["Codex 3", "Codex 4", "Codex 2"])
        renamed.quotaStore.move(locals[0].id, by: 1) // 应用里改名会触发同一个通知，编号记下来
        check(renamed, ["Codex 3", "Codex 4", "Codex 2"])
        locals[2].name = "Work"
        check(try open(locals), ["Codex 3", "Codex 4", "Work"])
    }

    /// 昵称正好写成“名字 · 电脑名”，也分得清。
    @Test func aNicknameLikeAComputerNameIsTold() throws {
        let state = try open([Local(account: "A", windows: [window("secondary", "weekly", 40)]), Local(name: "Codex · Desk c", account: "C", windows: [window("secondary", "weekly", 10)])],
                             remotes: [remote("c", account: "B", remaining: 84, title: nil)])
        #expect(Set(state.entries.map(\.name)) == ["Codex", "Codex · Desk c", "Codex · Desk c 1"])
    }

    /// 别的电脑上的同名账号用电脑名区分，状态栏里写得下。
    @Test func remoteTwinsAreToldByComputer() throws {
        let state = try open([Local(account: "A", windows: [window("secondary", "weekly", 40)])], remotes: [remote("c", account: "B", remaining: 84, title: nil)])
        for entry in state.entries { state.pin(entry.historyWindows[0], of: entry) }
        #expect(Set(state.entries.map(\.name)) == ["Codex", "Codex · Desk c"])
        let notes = state.pinnedSlots(at: now).compactMap { slot -> String? in
            if case let .quota(_, _, note, _) = slot.segment(at: now, among: state.statusBarPins) { note } else { nil }
        }
        let week = LocalizedMessage("window.weekly").short.text, expected: Set<String> = ["Codex · \(week)", "Desk c · \(week)"]
        #expect(Set(notes) == expected, "\(notes)")
    }
}
