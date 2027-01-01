import Foundation
import Testing
@testable import PulseBar

@MainActor struct QuotaExportTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func file(_ snapshot: ProviderSnapshot, provider: String) throws -> StatusFile {
        let source = QuotaSource(id: UUID(), providerID: provider, nickname: "private", regionID: nil, options: [:], addedAt: now)
        let entry = QuotaStore.Entry(source: source, provider: try #require(ProviderRegistry.provider(provider)),
                                     state: .init(snapshot: snapshot), effectiveRefreshMinutes: 2)
        return StatusFile(me: "local", entries: [entry], usage: UsageSummary(days: [], cells: [:]), usageReadAt: nil, calendar: .current, now: now, includeBalances: true)
    }

    @Test func providerContract() throws {
        let path = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/quota-cli/providers.json")
        let ids = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: path))
        #expect(ids == Set(ProviderRegistry.all.map { $0.descriptor.id }))
    }

    @Test func oldOptInDoesNotGrantBalances() throws {
        let name = "pb-cli-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "pb.statusFile")
        let state = AppState.isolated(defaults)
        let directory = state.statusFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(state.writesStatusFile && !state.includesStatusBalances)
        let source = QuotaSource(id: UUID(), providerID: "deepseek", nickname: nil, regionID: nil, options: [:], addedAt: now)
        let snapshot = ProviderSnapshot(fetchedAt: now, balanceAmounts: [.init(currency: "CNY", kind: .total, value: 4.75)])
        try state.quotaStore.add(source, secret: nil, snapshot: snapshot)
        #expect(state.statusFile.sources.first?.balances == nil)
        state.writesStatusFile = false
        state.writesStatusFile = true
        #expect(state.includesStatusBalances)
        #expect(state.statusFile.sources.first?.balances?.first?.value == 4.75)
        #expect(try String(contentsOf: state.statusFileURL, encoding: .utf8).contains("4.75"))
        state.writesStatusFile = false
        #expect(!state.includesStatusBalances && !FileManager.default.fileExists(atPath: state.statusFileURL.path))
    }

    @Test func aliasesFollowDeviceNameAndRewriteTheFile() throws {
        #expect(StatusFile.Machine.alias(" \n ") == nil)
        #expect(StatusFile.Machine.alias("  Mac\nmini\u{1B} ") == "Mac mini")
        #expect(StatusFile.Machine.alias(String(repeating: "机", count: 40)) == String(repeating: "机", count: 32))

        let name = "pb-alias-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let state = AppState.isolated(defaults), directory = state.statusFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try state.quotaStore.add(QuotaSource(id: UUID(), providerID: "deepseek", options: [:], addedAt: now), secret: nil, snapshot: ProviderSnapshot(fetchedAt: now))
        state.writesStatusFile = true
        func written() throws -> String { try String(contentsOf: state.statusFileURL, encoding: .utf8) }
        state.sync.deviceName = " mf "
        #expect(try written().contains(#""alias" : "mf""#))
        state.sync.deviceName = "   "
        #expect(try !written().contains("alias"))
    }

    @Test func renamingDeviceDoesNotClearQuotaGroupsWhenSyncStartupFails() async throws {
        struct MissingCode: SyncCodeStorage {
            func read() throws -> SyncCode? { nil }
            func save(_ code: SyncCode) throws {}
            func delete() throws {}
        }
        let name = "pb-rename-safe-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let directory = FileManager.default.temporaryDirectory.appending(path: name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        defaults.set(true, forKey: "pb.sync.enabled")
        defaults.set(["remote-device src-1": "claude acct"], forKey: "pb.quotaGroups")
        let store = QuotaStore(defaults: defaults, directory: directory, readSecret: { _ in fatalError("unexpected secret read") })
        try store.add(QuotaSource(id: UUID(), providerID: "deepseek", options: [:], addedAt: now), secret: nil, snapshot: ProviderSnapshot(fetchedAt: now))
        let usage = directory.appending(path: "usage.sqlite")
        let sync = SyncCenter(me: "local", defaults: defaults, secrets: MissingCode(), usageURL: usage,
                              devicesURL: directory.appending(path: "devices.sqlite"), history: store.historyStore, discovers: false)
        let state = AppState(defaults: defaults, quotaStore: store, usageSources: UsageSourceConfig(), usageDatabaseURL: usage, sync: sync)
        state.writesStatusFile = true
        await sync.resume()
        #expect(sync.problem != nil && sync.devices.isEmpty)

        sync.deviceName = "Studio Mac"
        #expect(state.quotaGroups == [SyncMember(device: "remote-device", ref: "src-1"): "claude acct"])
        #expect(try String(contentsOf: state.statusFileURL, encoding: .utf8).contains(#""alias" : "Studio Mac""#))
        // 设备列表加载完成后，即使存在网络/监听错误，移除的远端设备仍会正常裁剪。
        sync.show(([], [:]), hasNews: true)
        #expect(state.quotaGroups.isEmpty)
    }

    @Test func legacySnapshotSurvivesFailedFirstWriteWithWarning() throws {
        let name = "pb-upgrade-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appending(path: name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            chmod(directory.path, 0o700)
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: name)
        }
        func launch() -> AppState {
            let store = QuotaStore(defaults: defaults, directory: directory, readSecret: { _ in fatalError("unexpected secret read") })
            return AppState(defaults: defaults, quotaStore: store, usageSources: UsageSourceConfig(), usageDatabaseURL: directory.appending(path: "usage.sqlite"))
        }
        let fixture = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/quota-cli/legacy.status.json")
        let old = try Data(contentsOf: fixture), url = directory.appending(path: "status.json")
        try old.write(to: url)
        #expect(launch().statusFileError == nil) // 从未开启过，不检查同名文件。
        defaults.set(true, forKey: "pb.statusFile")
        let app = launch()
        try #require(chmod(directory.path, 0o500) == 0)
        app.quotaStore.onChange?()
        #expect(app.statusFileError != nil && !app.includesStatusBalances)
        app.writesStatusFile = false
        #expect(!app.includesStatusBalances && app.statusFileError?.key == "settings.statusFile.unverified")
        try #require(chmod(directory.path, 0o700) == 0)
        let relaunched = launch()
        #expect(!relaunched.writesStatusFile && relaunched.statusFileError?.key == "settings.statusFile.unverified")
        #expect(try Data(contentsOf: url) == old)
        try FileManager.default.removeItem(at: url)
        relaunched.quotaStore.onChange?()
        #expect(relaunched.statusFileError == nil && launch().statusFileError == nil)
    }

    @Test(arguments: ["original", "replacement", "edited", "symlink"])
    func retryOnlyOurUndeletedExport(_ file: String) throws {
        let name = "pb-revoke-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        let directory = FileManager.default.temporaryDirectory.appending(path: name), manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            chmod(directory.path, 0o700)
            try? manager.removeItem(at: directory)
            defaults.removePersistentDomain(forName: name)
        }
        func launch() -> AppState {
            let store = QuotaStore(defaults: defaults, directory: directory, readSecret: { _ in fatalError("unexpected secret read") })
            return AppState(defaults: defaults, quotaStore: store, usageSources: UsageSourceConfig(), usageDatabaseURL: directory.appending(path: "usage.sqlite"))
        }
        let app = launch(), url = app.statusFileURL
        let source = QuotaSource(id: UUID(), providerID: "deepseek", options: [:], addedAt: now)
        try app.quotaStore.add(source, secret: nil, snapshot: ProviderSnapshot(fetchedAt: now, balanceAmounts: [.init(currency: "CNY", kind: .total, value: 4.75)]))
        app.writesStatusFile = true
        #expect(try String(contentsOf: url, encoding: .utf8).contains("4.75"))
        try #require(chmod(directory.path, 0o500) == 0)
        app.writesStatusFile = false
        #expect(app.statusFileError != nil && !app.includesStatusBalances && manager.fileExists(atPath: url.path))
        let retry = launch()
        #expect(!retry.writesStatusFile && retry.statusFileError != nil)
        try #require(chmod(directory.path, 0o700) == 0)
        let foreign = Data("unrelated".utf8)
        switch file {
        case "replacement": try foreign.write(to: url, options: .atomic)
        case "edited": try foreign.write(to: url)
        case "symlink":
            let target = directory.appending(path: "target")
            try foreign.write(to: target)
            try manager.removeItem(at: url)
            try manager.createSymbolicLink(at: url, withDestinationURL: target)
        default: break
        }
        let recovered = launch()
        #expect(!recovered.writesStatusFile)
        if file == "original" {
            #expect(recovered.statusFileError == nil && !manager.fileExists(atPath: url.path))
        } else {
            #expect(recovered.statusFileError?.key == "settings.statusFile.unverified")
            #expect(try Data(contentsOf: url) == foreign)
        }
        try foreign.write(to: url)
        _ = launch()
        #expect(try Data(contentsOf: url) == foreign)
    }

    @Test func noInferredAmounts() throws {
        let previous = ProviderSnapshot(fetchedAt: now, balanceAmounts: [.init(currency: "USD", kind: .total, value: 0)])
        for provider in ["mimo", "commandcode"] {
            #expect(try file(previous, provider: provider).sources.first?.balances == nil)
        }
        let bad = ProviderSnapshot(fetchedAt: now, balanceAmounts: [.init(currency: "private", kind: .total, value: 1)])
        let source = try #require(file(bad, provider: "deepseek").sources.first)
        #expect(source.balances == nil && source.partial)
        let command = try CommandCodeProvider().parse(
            credits: Data(#"{"credits":{"monthlyCredits":12.5}}"#.utf8),
            subscription: Data(#"{"data":{"status":"active","currentPeriodEnd":"2027-01-15T10:00:00Z"}}"#.utf8), now: now)
        let balances = try #require(file(command, provider: "commandcode").sources.first?.balances)
        #expect(balances.count == 1 && balances.first?.unit == "credits" && balances.first?.value == 12.5)
        #expect(balances.first?.resetsAt == QuotaDates.iso("2027-01-15T10:00:00Z"))
    }

    @Test func anonymousFactsAndPermissions() throws {
        var snapshot = ProviderSnapshot(plan: "private", account: "private", fetchedAt: now)
        snapshot.windows = [QuotaWindow(id: "primary", label: LocalizedMessage("window.weekly"), usedPercent: 14,
                                        resetsAt: nil, duration: 604800, expiresAt: now.addingTimeInterval(60))]
        snapshot.notes = [.verbatim("private")]
        snapshot.balanceAmounts = [.init(currency: "USD", kind: .total, value: 3.25)]
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try file(snapshot, provider: "deepseek").write(to: url)
        let data = try Data(contentsOf: url)
        #expect(!String(decoding: data, as: UTF8.self).contains("private"))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let source = try #require((json["sources"] as? [[String: Any]])?.first)
        let window = try #require((source["windows"] as? [[String: Any]])?.first)
        #expect(window["period"] as? String == "week")
        #expect(window["expiresAt"] as? Int == 1_800_000_060)
        #expect(source["partial"] as? Bool == true)
        #expect((source["balances"] as? [[String: Any]])?.first?["value"] as? Double == 3.25)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    }
}
