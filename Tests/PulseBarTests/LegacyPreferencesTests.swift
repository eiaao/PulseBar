import Foundation
import Testing
@testable import PulseBar

/// 用专门的临时标识，不碰真实的偏好设置。
struct LegacyPreferencesTests {
    private let old = "pb-legacy-\(UUID().uuidString)", new = "pb-current-\(UUID().uuidString)"

    private func write(_ values: [String: Any], to domain: String) { UserDefaults.standard.setPersistentDomain(values, forName: domain) }
    private func read(_ domain: String) -> [String: Any] { UserDefaults.standard.persistentDomain(forName: domain) ?? [:] }
    private func cleanUp() { for domain in [old, new] { UserDefaults.standard.removePersistentDomain(forName: domain) } }

    @Test func bringsEverythingOver() {
        defer { cleanUp() }
        let date = Date(timeIntervalSince1970: 1_798_000_000), hotKey = Data("null".utf8)
        // AppleLanguages 在全局设置里也有，不能因此当成新标识已经设过。
        write(["pb.refreshInterval": 5, "pb.hotKey": hotKey, "pb.usageAsOf": ["claude": date], "AppleLanguages": ["ja"], "NSStatusItem Preferred Position Item-0": 321.5], to: old)
        LegacyPreferences.migrate(from: old, to: new)
        let result = read(new)
        #expect(result["pb.refreshInterval"] as? Int == 5)
        #expect(result["pb.hotKey"] as? Data == hotKey)
        #expect(result["pb.usageAsOf"] as? [String: Date] == ["claude": date])
        #expect(result["AppleLanguages"] as? [String] == ["ja"])
        #expect(result["NSStatusItem Preferred Position Item-0"] as? Double == 321.5)
        #expect(read(old).count == 5) // 旧的留着，可以退回旧版
    }

    @Test func keepsNewValues() {
        defer { cleanUp() }
        write(["pb.refreshInterval": 5, "pb.appearance": "dark"], to: old)
        write(["pb.refreshInterval": 10], to: new)
        LegacyPreferences.migrate(from: old, to: new)
        #expect(read(new)["pb.refreshInterval"] as? Int == 10)
        #expect(read(new)["pb.appearance"] as? String == "dark")
    }

    /// 迁移后在新版里清掉的设置，下次启动不能又回来。
    @Test func migratesOnce() {
        defer { cleanUp() }
        write(["pb.timeZone": "Asia/Tokyo"], to: old)
        LegacyPreferences.migrate(from: old, to: new)
        #expect(read(new)["pb.timeZone"] as? String == "Asia/Tokyo")
        UserDefaults(suiteName: new)!.removeObject(forKey: "pb.timeZone")
        LegacyPreferences.migrate(from: old, to: new)
        #expect(read(new)["pb.timeZone"] == nil)
    }

    /// 打包脚本和代码里的标识不一致时，迁移不会运行，也没有任何提示。
    @Test func packagedWithTheSameIdentifier() throws {
        let script = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Scripts/build_app.sh")
        #expect(try String(contentsOf: script, encoding: .utf8).contains("<key>CFBundleIdentifier</key><string>\(LegacyPreferences.appID)</string>"))
    }
}
