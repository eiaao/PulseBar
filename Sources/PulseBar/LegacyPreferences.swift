import Foundation

/// 公开发布前的版本标识是 `com.local.pulsebar`。偏好设置按标识分开存，换标识后第一次启动时抄过来。
enum LegacyPreferences {
    /// 和 `Scripts/build_app.sh` 里的 CFBundleIdentifier 一致。
    static let appID = "top.pulsebar.app"
    private static let migratedKey = "pb.migratedPreferences"

    static func migrate(from old: String = "com.local.pulsebar", to new: String = appID) {
        let defaults = UserDefaults.standard, current = defaults.persistentDomain(forName: new) ?? [:]
        // 只迁移一次：以后在新版里清掉的设置，不能又从旧的那份回来。
        guard current[migratedKey] == nil else { return }
        var merged = (defaults.persistentDomain(forName: old) ?? [:]).merging(current) { $1 }
        merged[migratedKey] = true
        defaults.setPersistentDomain(merged, forName: new)
    }
}
