import AppKit
import Foundation
import ServiceManagement
import SwiftUI
import Testing
@testable import PulseBar

@MainActor
struct UpdateTests {
    private final class Server {
        var status = 200, body = #"{"tag_name":"v0.2.0"}"#
        var error: ProviderError?
        var headers: [String: String] = [:]
        var requests: [(URL, [String: String])] = []
    }

    private let server = Server()
    private let defaults = UserDefaults(suiteName: "pb-update-\(UUID().uuidString)")!
    private let now = Date(timeIntervalSince1970: 1_798_000_000)

    private func checker(_ current: String = "0.1.0") -> UpdateChecker {
        UpdateChecker(defaults: defaults, current: AppVersion(current)!) { [server] url, headers in
            server.requests.append((url, headers))
            if let error = server.error { throw error }
            return HTTPResult(data: Data(server.body.utf8), response: HTTPURLResponse(url: url, statusCode: server.status, httpVersion: nil, headerFields: server.headers)!)
        }
    }

    @Test(arguments: [("0.1.0", "0.1.0", false), ("0.1.0", "v0.1.1", true), ("0.9.0", "0.10.0", true), ("1.0", "1.0.0", false), ("1.0.1", "1.0", false), ("2.0.0", "v1.9.9", false)])
    func compares(current: String, latest: String, isNewer: Bool) throws {
        #expect(try #require(AppVersion(latest)) > #require(AppVersion(current)) ? isNewer : !isNewer)
    }

    @Test(arguments: ["", "v", "latest", "1.2-beta", "1..2", "１.2"]) func rejectsOtherTags(tag: String) { #expect(AppVersion(tag) == nil) }

    @Test func findsANewerVersion() async {
        let checker = checker()
        #expect(checker.checkedAt == nil && checker.available == nil)
        await checker.check(now: now)
        #expect(checker.available?.text == "0.2.0" && checker.checkedAt == now && checker.failure == nil)
        // 重启后还记得；装了新版就不再提示。
        #expect(self.checker().available?.text == "0.2.0")
        #expect(self.checker("0.2.0").available == nil)
    }

    /// 断网、限流、没有发布、内容不对：都要说没查成，不能当成“已是最新”。
    @Test func failuresAreNotUpToDate() async {
        let checker = checker()
        server.error = .network(LocalizedMessage("error.network.offline", ["host": "api.github.com"]))
        await checker.check(now: now)
        #expect(checker.failure?.key == "error.network.offline" && checker.checkedAt == nil)
        server.error = nil
        for (status, body, key) in [(403, "{}", "error.http"), (404, "{}", "error.update.noRelease"), (200, "<html>", "error.responseChanged"), (200, #"{"tag_name":"nightly"}"#, "error.responseChanged")] {
            (server.status, server.body) = (status, body)
            await checker.check(now: now)
            #expect(checker.failure?.key == key && checker.checkedAt == nil)
        }
        (server.status, server.body) = (200, #"{"tag_name":"v0.1.0"}"#)
        await checker.check(now: now)
        #expect(checker.failure == nil && checker.checkedAt == now && checker.available == nil)
        // 之后又断网：上次查成的时间不变，同时写明这次没查成。
        server.error = .network(LocalizedMessage("error.network.offline", ["host": "api.github.com"]))
        await checker.check(now: now.addingTimeInterval(60))
        #expect(checker.failure != nil && checker.checkedAt == now)
    }

    /// 限流要写明原因和什么时候可以再试；普通的 403 照原样写。
    @Test(arguments: [
        (429, ["Retry-After": "60"], 60), (429, [:], 300), (403, ["Retry-After": "120"], 120),
        (403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "RESET"], 1800), (403, ["X-RateLimit-Remaining": "12"], nil), (403, [:], nil),
    ] as [(Int, [String: String], Double?)]) func rateLimits(status: Int, headers: [String: String], wait: Double?) async {
        let now = Date(), checker = checker()
        server.status = status
        server.headers = headers.mapValues { $0 == "RESET" ? String(Int(now.timeIntervalSince1970) + 1800) : $0 }
        await checker.check(now: now)
        guard let wait else { return #expect(checker.failure == ProviderError.http(status: 403, host: "api.github.com").message) }
        // 只写到分钟，跨分钟时差一格。
        let possible = [-1, 0, 1].map { ProviderError.rateLimited(retryAt: now + wait + $0).message }
        #expect(checker.failure.map(possible.contains) == true && checker.checkedAt == nil)
    }

    @Test func automaticChecks() async {
        let checker = checker()
        await checker.checkIfDue(now: now)
        await checker.checkIfDue(now: now.addingTimeInterval(86399))
        #expect(server.requests.count == 1)
        server.status = 500
        await checker.checkIfDue(now: now.addingTimeInterval(86400))
        await checker.checkIfDue(now: now.addingTimeInterval(86400 + 3599))
        #expect(server.requests.count == 2)
        await checker.checkIfDue(now: now.addingTimeInterval(86400 + 3600))
        #expect(server.requests.count == 3)
        checker.isAutomatic = false
        await checker.checkIfDue(now: now.addingTimeInterval(9 * 86400))
        #expect(server.requests.count == 3 && !self.checker().isAutomatic)
    }

    /// 请求里的内容都是固定的。
    @Test func requestSaysNothingAboutTheUser() async throws {
        await checker().check(now: now)
        let (url, headers) = try #require(server.requests.first)
        #expect(url.absoluteString == "https://api.github.com/repos/eiaao/PulseBar/releases/latest")
        #expect(headers == ["Accept": "application/vnd.github+json", "Accept-Language": "en", "User-Agent": "PulseBar"])
    }

    // MARK: 登录时打开

    private final class FakeService: LoginService {
        var status = SMAppService.Status.notRegistered
        var refuses = false
        func register() throws {
            if refuses { throw CocoaError(.featureUnsupported) }
            status = .enabled
        }
        func unregister() throws { status = .notRegistered }
    }

    /// 显示的是系统里的实际状态，不是用户上次点了什么。
    @Test func loginItemFollowsTheSystem() {
        let service = FakeService(), item = LoginItem(service: service)
        #expect(!item.isOn)
        item.set(true)
        #expect(item.isOn && item.problem == nil)
        service.status = .requiresApproval // 用户在系统设置里关掉了
        item.refresh()
        #expect(!item.isOn && item.needsApproval)
        item.set(false)
        #expect(!item.isOn && !item.needsApproval)
        service.refuses = true
        item.set(true)
        #expect(!item.isOn && item.problem != nil)
    }

    /// 人工看排版：`PB_RENDER_DIR` 指定输出目录。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PB_RENDER_DIR"] != nil), arguments: Catalog.languages) func rendersSettings(language: String) async throws {
        struct Denied: Notifier {
            func isAllowed() async -> Bool { false }
            func requestPermission() async throws -> Bool { false }
            func send(title: String, body: String) async throws {}
        }
        defaults.set("9.9.0", forKey: "pb.updateLatest")
        defaults.set(now, forKey: "pb.updateCheckedAt")
        defaults.set("Asia/Tokyo", forKey: "pb.timeZone")
        defaults.set(true, forKey: "pb.weeklyAlerts")
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-render-\(UUID().uuidString)")
        let state = AppState(defaults: defaults, quotaStore: QuotaStore(defaults: defaults, directory: home), usageSources: UsageSourceConfig(), usageDatabaseURL: home.appending(path: "usage.sqlite"), notifier: Denied())
        await state.alerts.updatePermission()
        I18n.shared.preview(language)
        defer { I18n.shared.preview(nil) }
        for (name, view, size) in [
            ("settings", AnyView(SettingsView(state: state, router: SettingsRouter())), NSSize(width: 740, height: 1420)),
            ("popover", AnyView(PopoverRootView(state: state)), NSSize(width: 408, height: 560)),
        ] {
            let hosting = NSHostingView(rootView: view.environment(\.colorScheme, .dark).frame(width: size.width, height: size.height))
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.appearance = NSAppearance(named: .darkAqua)
            hosting.layoutSubtreeIfNeeded()
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try #require(rep.representation(using: .png, properties: [:])).write(to: URL(filePath: ProcessInfo.processInfo.environment["PB_RENDER_DIR"]!).appending(path: "\(name)-\(language).png"))
        }
    }
}
