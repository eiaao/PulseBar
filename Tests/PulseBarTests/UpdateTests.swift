import AppKit
import Foundation
import ServiceManagement
import Sparkle
import SwiftUI
import Testing
@testable import PulseBar

@MainActor
struct UpdateTests {
    private final class FakeEngine: UpdateEngine {
        var onEvent: (UpdateEvent) -> Void = { _ in }
        var runs: [Bool] = []
        var refusal: UpdateError?
        func run(installing: Bool) throws {
            runs.append(installing)
            if let refusal { throw refusal }
        }
        func send(_ events: UpdateEvent...) { events.forEach(onEvent) }
    }

    private let engine = FakeEngine()
    private let defaults = UserDefaults(suiteName: "pb-update-\(UUID().uuidString)")!
    private let now = Date(timeIntervalSince1970: 1_798_000_000)

    private func updater(_ current: String = "0.1.0") -> AppUpdater { AppUpdater(defaults: defaults, current: AppVersion(current)!, engine: engine) }

    @Test(arguments: [("0.1.0", "0.1.0", false), ("0.1.0", "v0.1.1", true), ("0.9.0", "0.10.0", true), ("1.0", "1.0.0", false), ("1.0.1", "1.0", false), ("2.0.0", "v1.9.9", false)])
    func compares(current: String, latest: String, isNewer: Bool) throws {
        #expect(try #require(AppVersion(latest)) > #require(AppVersion(current)) ? isNewer : !isNewer)
    }

    @Test(arguments: ["", "v", "latest", "1.2-beta", "1..2", "１.2"]) func rejectsOtherTags(tag: String) { #expect(AppVersion(tag) == nil) }

    /// 查到新版只提示；用户点了才让引擎去装。
    @Test func installsOnlyWhenAsked() throws {
        let updater = updater()
        updater.check()
        #expect(updater.phase == .checking && engine.runs == [false])
        engine.send(.found(AppVersion("0.2.0")!), .finished)
        #expect(updater.available?.text == "0.2.0" && updater.checkedAt != nil && updater.phase == .idle && engine.runs == [false])
        // 重启后还记得；装了新版就不再提示。
        #expect(self.updater().available?.text == "0.2.0" && self.updater("0.2.0").available == nil)

        let again = self.updater()
        again.install()
        #expect(again.phase == .downloading(nil) && engine.runs == [false, true])
        again.install()
        #expect(engine.runs.count == 2)
        engine.send(.found(AppVersion("0.3.0")!), .downloading(0.5))
        #expect(again.phase == .downloading(0.5) && again.available?.text == "0.3.0")
        engine.send(.installing, .failed(LocalizedMessage("error.update.signature")))
        #expect(again.phase == .idle && again.installFailure?.key == "error.update.signature" && again.checkFailure == nil && again.available != nil)
        again.install()
        #expect(again.installFailure == nil)
        // 点的时候这一版已经撤回了。
        engine.send(.upToDate)
        #expect(again.phase == .idle && again.available == nil && self.updater().available == nil)
    }

    /// 没查成不能当成“已是最新”，上次查成的时间不变。
    @Test func failuresAreNotUpToDate() {
        let updater = updater()
        updater.check()
        engine.send(.failed(LocalizedMessage("error.network.offline", ["host": "pulsebar.top"])))
        #expect(updater.checkFailure?.key == "error.network.offline" && updater.checkedAt == nil && updater.phase == .idle)
        updater.check()
        engine.send(.upToDate)
        #expect(updater.checkFailure == nil && updater.checkedAt != nil && updater.available == nil)
        let checkedAt = updater.checkedAt
        engine.refusal = UpdateError(LocalizedMessage("error.update.localBuild"))
        updater.check()
        #expect(updater.checkFailure?.key == "error.update.localBuild" && updater.checkedAt == checkedAt && updater.phase == .idle)
    }

    @Test func automaticChecks() {
        let updater = updater(), now = Date()
        updater.checkIfDue(now: now)
        engine.send(.failed(.verbatim("x")))
        updater.checkIfDue(now: now + 3599)
        #expect(engine.runs == [false])
        updater.checkIfDue(now: now + 3600)
        #expect(engine.runs == [false, false])
        engine.send(.upToDate)
        updater.checkIfDue(now: now + 86000)
        #expect(engine.runs.count == 2)
        updater.checkIfDue(now: now + 86500)
        #expect(engine.runs.count == 3)
        engine.send(.upToDate)
        updater.isAutomatic = false
        updater.checkIfDue(now: now + 9 * 86400)
        #expect(engine.runs.count == 3 && !self.updater().isAutomatic)
    }

    /// Sparkle 把原因包在里层。
    @Test func explainsSparkleErrors() {
        func error(_ code: SUError, _ inner: NSError? = nil) -> NSError {
            NSError(domain: SUSparkleErrorDomain, code: Int(code.rawValue), userInfo: inner.map { [NSUnderlyingErrorKey: $0] } ?? [:])
        }
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://github.com/x")!])
        #expect(UpdateError(error(.downloadError, offline)).message == LocalizedMessage("error.network.offline", ["host": "github.com", "code": NSURLErrorNotConnectedToInternet]))
        #expect(UpdateError(error(.installationError, error(.validationError))).message.key == "error.update.signature")
        #expect(UpdateError(error(.runningFromDiskImageError)).message.key == "error.update.location")
        #expect(UpdateError(error(.installationCanceledError)).message.key == "error.update.permission")
        #expect(UpdateError(error(.relaunchError)).message.isVerbatim)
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
        func settings(_ destination: SettingsDestination) -> AnyView {
            let router = SettingsRouter()
            router.open(destination)
            return AnyView(SettingsView(state: state, router: router))
        }
        let pages = SettingsPane.allCases.map { ("settings-\($0.rawValue)", settings(.pane($0))) } + [("settings-add", settings(.addSubscription))]
        for (name, view, size) in pages.map({ ($0.0, $0.1, NSSize(width: 740, height: 600)) }) + pages.map({ ("\($0.0)-min", $0.1, NSSize(width: 680, height: 460)) })
            + [("popover", AnyView(PopoverRootView(state: state)), NSSize(width: 408, height: 560))] {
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
