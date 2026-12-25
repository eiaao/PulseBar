import AppKit
import Security
import ServiceManagement
import Sparkle
import UserNotifications

// 无主窗口的菜单栏应用，用来实测 Sparkle。所有行为由偏好控制（scenarios.sh 写入），所有结果写进日志。
let defaults = UserDefaults.standard
nonisolated(unsafe) let labVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as! String
let logURL = URL(fileURLWithPath: defaults.string(forKey: "lab.log")!)
let started = Date()

func log(_ text: String) {
    let line = "\(labVersion) pid=\(getpid()) +\(String(format: "%.1f", Date().timeIntervalSince(started)))s @\(String(format: "%.2f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000))) \(text)\n"
    let handle = try! FileHandle(forWritingTo: logURL)
    handle.seekToEndOfFile()
    handle.write(Data(line.utf8))
}

// MARK: - 钥匙串：四种存法

/// 关掉系统弹窗后读：要授权的条目返回 -25308（errSecInteractionNotAllowed），不会真的弹出来。
enum Keychain {
    static let service = Bundle.main.bundleIdentifier!
    static let separate = ["api-1", "api-2", "api-3", "sync-code"]

    static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    static func add(_ account: String, _ value: String) -> OSStatus {
        SecItemAdd(query(account).merging([kSecValueData as String: Data(value.utf8)]) { $1 } as CFDictionary, nil)
    }

    static func read(_ account: String) -> OSStatus {
        var out: CFTypeRef?
        return SecItemCopyMatching(query(account).merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &out)
    }

    static func update(_ account: String, _ value: String) -> OSStatus {
        SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: Data(value.utf8)] as CFDictionary)
    }

    /// 走 /usr/bin/security，值从标准输入进去，不出现在进程参数里。
    static func tool(_ command: String) -> (Int32, String) {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["-i"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try! process.run()
        input.fileHandleForWriting.write(Data((command + "\n").utf8))
        try! input.fileHandleForWriting.close()
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) { if process.isRunning { process.terminate() } }
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func seed() {
        for account in separate + ["merged"] { log("keychain add \(account): \(add(account, "secret-\(account)"))") }
        log("keychain add open: \(addOpen())")
        let hex = Data("secret-tool".utf8).map { String(format: "%02x", $0) }.joined()
        log("keychain add via security: \(tool("add-generic-password -U -s \(service) -a tool -T /usr/bin/security -X \(hex)"))")
    }

    /// 不限制哪个程序能读的条目。
    static func addOpen() -> OSStatus {
        var access: SecAccess?, list: CFArray?
        SecAccessCreate("open" as CFString, nil, &access)
        SecAccessCopyACLList(access!, &list)
        for acl in list as! [SecACL] { SecACLSetContents(acl, nil, "open" as CFString, []) }
        return SecItemAdd(query("open").merging([kSecValueData as String: Data("secret-open".utf8), kSecAttrAccess as String: access!]) { $1 } as CFDictionary, nil)
    }

    static func report() {
        // 每一版留一条自己写的，看后面的版本读不读得到。
        log("keychain add by-\(labVersion): \(add("by-\(labVersion)", "x"))")
        log("keychain by version: \(["1.0.0", "1.1.0", "1.2.0"].map { "\($0)=\(read("by-\($0)"))" }.joined(separator: " "))")
        let results = separate.map { "\($0)=\(read($0))" }.joined(separator: " ")
        log("keychain separate: \(results)")
        log("keychain open: \(read("open")); overwrite api-1: \(update("api-1", "new"))")
        log("keychain merged: \(read("merged"))")
        log("keychain via security: \(tool("find-generic-password -s \(service) -a tool -w"))")
    }
}

// MARK: - 更新

@MainActor
final class Lab: NSObject, NSApplicationDelegate, SPUUpdaterDelegate, SPUUserDriver {
    var updater: SPUUpdater!
    var item: NSStatusItem!
    /// 模拟“弹窗开着”：为真时不重启。
    var isBusy = false
    var installNow: (() -> Void)?

    func applicationDidFinishLaunching(_: Notification) {
        SecKeychainSetUserInteractionAllowed(false)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Lab \(labVersion)"
        log("launch path=\(Bundle.main.bundlePath) marker=\(defaults.string(forKey: "lab.marker") ?? "none")")
        if defaults.bool(forKey: "lab.seed") {
            defaults.set(false, forKey: "lab.seed")
            Keychain.seed()
            do { try SMAppService.mainApp.register() } catch { log("login item register failed: \(error)") }
        }
        if defaults.bool(forKey: "lab.keychain") { Keychain.report() }
        log("login item status=\(SMAppService.mainApp.status.rawValue) (1=enabled)")
        if defaults.bool(forKey: "lab.notify") {
            // provisional 不弹询问。
            UNUserNotificationCenter.current().getNotificationSettings { before in
                let was = before.authorizationStatus.rawValue
                if was == 0 { UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .provisional]) { ok, error in log("notification was=0 request=\(ok) \(error.map { "\($0)" } ?? "")") } }
                else { log("notification status=\(was) (3=provisional)") }
            }
        }
        updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
        // 不带版本、系统和界面语言
        updater.userAgentString = "PulseBar"
        updater.httpHeaders = ["Accept-Language": "en"]
        do { try updater.start() } catch { log("updater start failed: \(error)") }
        isBusy = defaults.bool(forKey: "lab.busy")
        if isBusy { DispatchQueue.main.asyncAfter(deadline: .now() + 6) { log("popover closed"); self.isBusy = false; self.installIfIdle() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if defaults.bool(forKey: "lab.manual") { self.updater.checkForUpdates() } else { self.updater.checkForUpdatesInBackground() }
        }
        // 测试用的应用自己退出，不留在菜单栏里。
        DispatchQueue.main.asyncAfter(deadline: .now() + defaults.double(forKey: "lab.lifetime")) {
            log("exit")
            try? SMAppService.mainApp.unregister()
            NSApp.terminate(nil)
        }
    }

    func installIfIdle() {
        guard !isBusy, let installNow else { return }
        log("idle, install and relaunch")
        self.installNow = nil
        installNow()
    }

    // SPUUpdaterDelegate
    func updater(_: SPUUpdater, didFindValidUpdate item: SUAppcastItem) { log("found \(item.displayVersionString)") }
    func updaterDidNotFindUpdate(_: SPUUpdater, error: Error) { log("no update: \((error as NSError).localizedDescription)") }
    func updater(_: SPUUpdater, didDownloadUpdate item: SUAppcastItem) { log("downloaded \(item.displayVersionString)") }
    func updater(_: SPUUpdater, failedToDownloadUpdate _: SUAppcastItem, error: Error) { log("download failed: \((error as NSError).localizedDescription)") }
    func updater(_: SPUUpdater, didAbortWithError error: Error) {
        let e = error as NSError
        log("aborted code=\(e.code): \(e.localizedDescription) | \((e.userInfo[NSUnderlyingErrorKey] as? NSError)?.localizedDescription ?? "")")
    }
    func updater(_: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock block: @escaping () -> Void) -> Bool {
        log("ready \(item.displayVersionString), busy=\(isBusy)")
        if defaults.bool(forKey: "lab.onQuit") { return false }
        installNow = block
        installIfIdle()
        return true
    }
    func updaterWillRelaunchApplication(_: SPUUpdater) { log("will relaunch") }

    // SPUUserDriver：不出窗口，记下来，按偏好自动回答。
    func show(_: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) { log("UI permission"); reply(.init(automaticUpdateChecks: false, sendSystemProfile: false)) }
    func showUserInitiatedUpdateCheck(cancellation _: @escaping () -> Void) { log("UI checking") }
    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        let accept = defaults.bool(forKey: "lab.manual")
        log("UI found \(item.displayVersionString) stage=\(state.stage.rawValue) reply=\(accept ? "install" : "later")")
        reply(accept ? .install : .dismiss)
    }
    func showUpdateReleaseNotes(with _: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_: Error) {}
    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) { log("UI not found"); acknowledgement() }
    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) { log("UI error: \((error as NSError).localizedDescription)"); acknowledgement() }
    func showDownloadInitiated(cancellation _: @escaping () -> Void) {}
    func showDownloadDidReceiveExpectedContentLength(_: UInt64) {}
    func showDownloadDidReceiveData(ofLength _: UInt64) {}
    func showDownloadDidStartExtractingUpdate() {}
    func showExtractionReceivedProgress(_: Double) {}
    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) { log("UI ready to install"); reply(.install) }
    func showInstallingUpdate(withApplicationTerminated _: Bool, retryTerminatingApplication _: @escaping () -> Void) {}
    func showUpdateInstalledAndRelaunched(_: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func dismissUpdateInstallation() {}
}

let lab = MainActor.assumeIsolated { Lab() }
NSApplication.shared.setActivationPolicy(.accessory)
NSApplication.shared.delegate = lab
NSApplication.shared.run()
