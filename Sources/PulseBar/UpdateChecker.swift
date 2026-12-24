import Foundation
import Observation

/// 看 GitHub 上有没有更新的正式版。只提示，不下载、不安装。
@MainActor
@Observable
final class UpdateChecker {
    static let downloadPage = URL(string: "https://github.com/eiaao/PulseBar/releases/latest")!
    private static let api = URL(string: "https://api.github.com/repos/eiaao/PulseBar/releases/latest")!

    /// 每天自动检查一次。
    var isAutomatic: Bool {
        didSet {
            defaults.set(isAutomatic, forKey: Self.automaticKey)
            if isAutomatic { Task { await checkIfDue() } }
        }
    }
    let current: AppVersion
    private(set) var isChecking = false
    /// 最近一次没查成的原因；查成了就清掉。
    private(set) var failure: LocalizedMessage?
    /// 上次查成的时间，和当时的最新版。
    private(set) var checkedAt: Date?
    private var latest: AppVersion?

    /// 比现在用的新才有值。
    var available: AppVersion? { latest.flatMap { $0 > current ? $0 : nil } }

    private var attemptedAt: Date?
    private let defaults: UserDefaults
    private let fetch: (URL, [String: String]) async throws -> HTTPResult
    private static let automaticKey = "pb.updateCheck"
    private static let checkedAtKey = "pb.updateCheckedAt"
    private static let latestKey = "pb.updateLatest"

    init(defaults: UserDefaults, current: AppVersion = .running, fetch: @escaping (URL, [String: String]) async throws -> HTTPResult = { try await HTTP.get($0, headers: $1) }) {
        self.defaults = defaults
        self.current = current
        self.fetch = fetch
        isAutomatic = defaults.object(forKey: Self.automaticKey) as? Bool ?? true
        checkedAt = defaults.object(forKey: Self.checkedAtKey) as? Date
        latest = defaults.string(forKey: Self.latestKey).flatMap(AppVersion.init)
    }

    /// 巡检时调用：查成后隔一天再查，没查成隔一小时再试。
    func checkIfDue(now: Date = Date()) async {
        guard isAutomatic, now.timeIntervalSince(checkedAt ?? .distantPast) >= 86400, now.timeIntervalSince(attemptedAt ?? .distantPast) >= 3600 else { return }
        await check(now: now)
    }

    func check(now: Date = Date()) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        attemptedAt = now
        do {
            let version = try await latestRelease()
            (latest, checkedAt, failure) = (version, now, nil)
            defaults.set(version.text, forKey: Self.latestKey)
            defaults.set(now, forKey: Self.checkedAtKey)
        } catch {
            failure = LocalizedMessage(error)
        }
    }

    private func latestRelease() async throws -> AppVersion {
        // 系统默认会带上应用和系统的版本、界面语言，这里都换成固定的。
        let result = try await fetch(Self.api, ["Accept": "application/vnd.github+json", "Accept-Language": "en", "User-Agent": "PulseBar"])
        if result.status == 404 { throw ProviderError.vendor(LocalizedMessage("error.update.noRelease")) }
        if result.status == 429 || result.status == 403, let retryAt = Self.limitedUntil(result.response) { throw ProviderError.rateLimited(retryAt: retryAt) }
        guard result.status == 200 else { throw ProviderError.http(status: result.status, host: result.host) }
        struct Release: Decodable { let tag_name: String }
        let tag = try QuotaJSON.decode(Release.self, from: result.data, what: .verbatim("GitHub Releases")).tag_name
        guard let version = AppVersion(tag) else { throw ProviderError.responseChanged(.verbatim(tag)) }
        return version
    }
}

extension UpdateChecker {
    /// GitHub 限流时返回 429，也可能是 403；403 还可能是别的原因，要有限流的响应头才算。
    private static func limitedUntil(_ response: HTTPURLResponse) -> Date? {
        if response.value(forHTTPHeaderField: "Retry-After") != nil { return HTTP.retryAfter(response) }
        if response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
            return response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(Double.init).map(Date.init(timeIntervalSince1970:)) ?? HTTP.retryAfter(response)
        }
        return response.statusCode == 429 ? HTTP.retryAfter(response) : nil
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
