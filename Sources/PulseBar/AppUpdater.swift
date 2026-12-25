import AppKit
import Observation
import Sparkle
import SwiftUI

/// 应用内更新。每天只查有没有新版；用户点了才下载、校验、安装并重启。
@MainActor
@Observable
final class AppUpdater {
    enum Phase: Equatable {
        case idle, checking
        /// 已下载的比例；还不知道总大小时为 nil。
        case downloading(Double?)
        case installing
    }

    /// 每天自动检查一次。
    var isAutomatic: Bool {
        didSet {
            defaults.set(isAutomatic, forKey: Self.automaticKey)
            if isAutomatic { checkIfDue() }
        }
    }
    let current: AppVersion
    private(set) var phase = Phase.idle
    /// 最近一次没查成的原因；查成了就清掉。
    private(set) var checkFailure: LocalizedMessage?
    /// 最近一次没装上的原因；再点一次就清掉。
    private(set) var installFailure: LocalizedMessage?
    /// 上次查成的时间，和当时的最新版。
    private(set) var checkedAt: Date?
    private var latest: AppVersion?

    /// 比现在用的新才有值。
    var available: AppVersion? { latest.flatMap { $0 > current ? $0 : nil } }
    /// 某一版的发布页：更新说明，也能手动下载。
    static func releasePage(_ version: AppVersion) -> URL { URL(string: "https://github.com/eiaao/PulseBar/releases/tag/v\(version.text)")! }

    private var attemptedAt: Date?
    private var isInstalling = false
    private let defaults: UserDefaults
    private let engine: any UpdateEngine
    private static let automaticKey = "pb.updateCheck"
    private static let checkedAtKey = "pb.updateCheckedAt"
    private static let latestKey = "pb.updateLatest"

    init(defaults: UserDefaults, current: AppVersion = .running, engine: (any UpdateEngine)? = nil) {
        self.defaults = defaults
        self.current = current
        let engine = engine ?? SparkleEngine()
        self.engine = engine
        isAutomatic = defaults.object(forKey: Self.automaticKey) as? Bool ?? true
        checkedAt = defaults.object(forKey: Self.checkedAtKey) as? Date
        latest = defaults.string(forKey: Self.latestKey).flatMap(AppVersion.init)
        engine.onEvent = { [weak self] in self?.handle($0) }
    }

    /// 巡检时调用：查成后隔一天再查，没查成隔一小时再试。
    func checkIfDue(now: Date = Date()) {
        guard isAutomatic, now.timeIntervalSince(checkedAt ?? .distantPast) >= 86400, now.timeIntervalSince(attemptedAt ?? .distantPast) >= 3600 else { return }
        check(now: now)
    }

    func check(now: Date = Date()) {
        guard phase == .idle else { return }
        attemptedAt = now
        begin(installing: false)
    }

    /// 重新查一次再装，所以装的总是当时最新的那版。
    func install() {
        guard phase == .idle else { return }
        installFailure = nil
        begin(installing: true)
    }

    private func begin(installing: Bool) {
        isInstalling = installing
        phase = installing ? .downloading(nil) : .checking
        do { try engine.run(installing: installing) } catch { handle(.failed(LocalizedMessage(error))) }
    }

    private func handle(_ event: UpdateEvent) {
        switch event {
        case let .found(version): record(version)
        case .upToDate:
            record(nil)
            phase = .idle
        case let .downloading(fraction): phase = .downloading(fraction)
        case .installing: phase = .installing
        case .finished: phase = .idle
        case let .failed(reason):
            if isInstalling { installFailure = reason } else { checkFailure = reason }
            phase = .idle
        }
    }

    private func record(_ version: AppVersion?) {
        let now = Date()
        (latest, checkedAt, checkFailure) = (version, now, nil)
        defaults.set(version?.text, forKey: Self.latestKey)
        defaults.set(now, forKey: Self.checkedAtKey)
    }
}

enum UpdateEvent {
    case found(AppVersion), upToDate, downloading(Double?), installing, finished, failed(LocalizedMessage)
}

/// 查更新和装更新的那一层；测试时换成假的。
@MainActor
protocol UpdateEngine: AnyObject {
    var onEvent: (UpdateEvent) -> Void { get set }
    /// `installing` 为 false 时只查，绝不下载。
    func run(installing: Bool) throws
}

// MARK: - 界面

extension AppUpdater {
    /// 正在下载或安装时的说明。
    var progressText: String? {
        switch phase {
        case .idle, .checking: nil
        case .downloading(nil): t("popover.update.preparing")
        case let .downloading(fraction?): t("popover.update.downloading", ["percent": Int(fraction * 100)])
        case .installing: t("popover.update.installing")
        }
    }
}

/// 弹窗底部和设置里共用。
struct UpdateButton: View {
    let updates: AppUpdater

    var body: some View {
        Button(t(updates.installFailure == nil ? "popover.update.install" : "popover.update.retry")) { updates.install() }
            .controlSize(.small)
            .fixedSize()
            .disabled(updates.phase != .idle)
    }
}

// MARK: - Sparkle

/// 界面都由自己画，所以 Sparkle 问什么都直接回答：用户点过“更新并重启”的就装。
@MainActor
final class SparkleEngine: NSObject, UpdateEngine, SPUUpdaterDelegate, SPUUserDriver {
    var onEvent: (UpdateEvent) -> Void = { _ in }
    private var updater: SPUUpdater?
    private var expected: UInt64 = 0, received: UInt64 = 0

    func run(installing: Bool) throws {
        let updater = try updater ?? start()
        if installing { updater.checkForUpdates() } else { updater.checkForUpdateInformation() }
    }

    private func start() throws -> SPUUpdater {
        guard Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil else { throw UpdateError(LocalizedMessage("error.update.localBuild")) }
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        // 系统默认会带上应用和系统的版本、界面语言，这里都换成固定的。
        updater.userAgentString = "PulseBar"
        updater.httpHeaders = ["Accept-Language": "en"]
        try updater.start()
        self.updater = updater
        return updater
    }

    // SPUUpdaterDelegate

    func updater(_: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        guard let version = AppVersion(item.displayVersionString) else { return onEvent(.failed(ProviderError.responseChanged(.verbatim(item.displayVersionString)).message)) }
        onEvent(.found(version))
    }

    /// 每次查或装结束时都会来，不管成没成。
    func updater(_: SPUUpdater, didFinishUpdateCycleFor _: SPUUpdateCheck, error: (any Error)?) {
        guard let error = error as NSError? else { return onEvent(.finished) }
        onEvent(error.domain == SUSparkleErrorDomain && error.code == Int(SUError.noUpdateError.rawValue) ? .upToDate : .failed(UpdateError(error).message))
    }

    // SPUUserDriver

    func show(_: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) { reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false)) }
    func showUserInitiatedUpdateCheck(cancellation _: @escaping () -> Void) {}
    /// 偏好 `SUEnableAutomaticChecks` 能打开 Sparkle 自己的定时检查，那种不是用户点的，只提示、不装。
    func showUpdateFound(with _: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) { reply(state.userInitiated ? .install : .dismiss) }
    func showUpdateReleaseNotes(with _: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_: any Error) {}
    func showUpdateNotFoundWithError(_: any Error, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showUpdaterError(_: any Error, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func showDownloadInitiated(cancellation _: @escaping () -> Void) { (expected, received) = (0, 0) }
    func showDownloadDidReceiveExpectedContentLength(_ length: UInt64) { expected = length }
    func showDownloadDidReceiveData(ofLength length: UInt64) {
        received += length
        if expected > 0 { onEvent(.downloading(min(1, Double(received) / Double(expected)))) }
    }
    func showDownloadDidStartExtractingUpdate() { onEvent(.installing) }
    func showExtractionReceivedProgress(_: Double) {}
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // 配置窗口里开着编辑框时，系统默认会拒绝退出。
        for window in NSApp.windows { window.preventsApplicationTerminationWhenModal = false }
        reply(.install)
    }
    func showInstallingUpdate(withApplicationTerminated _: Bool, retryTerminatingApplication _: @escaping () -> Void) {}
    func showUpdateInstalledAndRelaunched(_: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func dismissUpdateInstallation() {}
}

struct UpdateError: LocalizedMessageError {
    let message: LocalizedMessage

    init(_ message: LocalizedMessage) { self.message = message }

    /// 常见的几种用自己的说法，其余照原文。原因常常包在里层。
    init(_ error: NSError) {
        let chain = sequence(first: error) { $0.userInfo[NSUnderlyingErrorKey] as? NSError }
        for error in chain {
            if error.domain == NSURLErrorDomain {
                let host = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.host() ?? "pulsebar.top"
                message = HTTP.describe(URLError(URLError.Code(rawValue: error.code)), host: host)
                return
            }
            guard error.domain == SUSparkleErrorDomain, let code = SUError(rawValue: OSStatus(error.code)) else { continue }
            switch code {
            case .runningFromDiskImageError, .runningTranslocated: message = LocalizedMessage("error.update.location"); return
            case .appcastParseError, .signatureError, .validationError: message = LocalizedMessage("error.update.signature"); return
            case .authenticationFailure, .installationCanceledError, .installationWriteNoPermissionError: message = LocalizedMessage("error.update.permission"); return
            default: continue
            }
        }
        message = .verbatim(error.localizedDescription)
    }
}

/// `1.2.3` 或 `v1.2.3`。
struct AppVersion: Comparable {
    let text: String
    private let parts: [Int]

    /// `swift run` 出来的没有版本号，算 0。
    static let running = AppVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")!

    init?(_ tag: String) {
        text = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        let numbers = text.split(separator: ".", omittingEmptySubsequences: false).map { $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) ? Int($0) : nil }
        guard !numbers.contains(nil) else { return nil }
        // 1.2 和 1.2.0 是同一个版本。
        parts = Array(numbers.compactMap { $0 }.reversed().drop { $0 == 0 }.reversed())
    }

    static func == (a: AppVersion, b: AppVersion) -> Bool { a.parts == b.parts }
    static func < (a: AppVersion, b: AppVersion) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
}
