import Foundation

/// Only the fields consumed from status.json v1. Free-form names, IDs and error text
/// never enter the report. Keep this executable independent of the GUI and providers.
private struct Snapshot: Decodable {
    let version: Int
    let resultScoped: Bool?
    let writtenAt: Epoch
    let sources: [Source]

    struct Epoch: Decodable {
        let date: Date

        init(from decoder: Decoder) throws {
            let seconds = try decoder.singleValueContainer().decode(Int.self)
            guard (0...253_402_300_799).contains(seconds) else { throw CLIError.invalid }
            date = Date(timeIntervalSince1970: Double(seconds))
        }
    }

    struct Source: Decodable {
        let id, provider, name: String
        let readAt: Epoch?
        let error: String?
        let partial: Bool?
        let lastKnown: Bool?
        let windows: [Window]
        let balances: [Balance]?
    }

    struct Window: Decodable {
        let id, name: String
        let period: String?
        let measured: Bool?
        let remaining: Int
        let resetsAt, expiresAt: Epoch?

        var label: String {
            if let period, (1...23).contains(where: { period == "\($0)h" }) { return period }
            return switch period ?? id {
            case "5h", "five_hour": "5h"
            case "weekly", "week": "week"
            case "monthly", "month": "month"
            case "daily", "day": "day"
            case "plan", "subscription": "plan"
            case "primary": "primary"
            case "secondary": "secondary"
            default: "window"
            }
        }
    }

    struct Balance: Decodable {
        let kind: BalanceKind
        let unit: UnitCode
        let value: Decimal
        let resetsAt, expiresAt: Epoch?
    }
}

enum BalanceKind: String, Codable { case total, toppedUp = "topped_up", granted, included }
enum UnitCode: String, Codable { case CNY, USD, EUR, credits }

/// A missing result is an explicit JSON null in every version 1 response.
@propertyWrapper struct Nullable<T: Encodable>: Encodable {
    var wrappedValue: T?
    init(wrappedValue: T?) { self.wrappedValue = wrappedValue }
    func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        try single.encode(wrappedValue)
    }
}

struct QuotaReport: Encodable {
    enum Status: String, Encodable {
        case ok, partial, stale, unknown, error

        static func summarize(_ states: [Status], incomplete: Bool = false) -> Status {
            if states.contains(.partial) { return .partial }
            if states.contains(.ok) { return incomplete || states.contains { $0 != .ok } ? .partial : .ok }
            if states.contains(.error) { return .error }
            return states.contains(.stale) ? .stale : .unknown
        }
    }

    struct Window: Encodable {
        let name: String
        let status: Status
        @Nullable var remainingPercent: Int?
        @Nullable var resetsAt: Date?
        @Nullable var expiresAt: Date?
    }

    struct Balance: Encodable {
        let kind: BalanceKind
        let status: Status
        @Nullable var value: Decimal?
        let unit: UnitCode
        @Nullable var resetsAt: Date?
        @Nullable var expiresAt: Date?
    }

    struct Subscription: Encodable {
        let id, provider: String
        let status: Status
        @Nullable var error: String?
        @Nullable var readAt: Date?
        @Nullable var ageSeconds: Int?
        let windows: [Window]
        let balances: [Balance]
    }

    let version = 1
    let asOf, writtenAt: Date
    @Nullable var ageSeconds: Int?
    let status: Status
    let subscriptions: [Subscription]

    // Match ProviderRegistry; never echo an untrusted identifier, even from a newer app.
    static let providers: Set<String> = [
        "antigravity", "ark", "bailian", "claude", "claudeapi", "codex", "commandcode", "copilot",
        "deepseek", "factory", "glm", "grokbot", "grokcli", "kimi", "mimo", "minimax", "mistral",
        "moonshot", "muse", "ollama", "openaiapi", "opencodego", "openrouter", "qoder", "qwencloud",
        "sakana", "stepfun", "xai",
    ]

    init(data: Data, provider filter: String?, now: Date) throws {
        let file = try JSONDecoder().decode(Snapshot.self, from: data)
        guard file.version == 1, file.sources.allSatisfy({ source in
            !source.id.isEmpty && !source.provider.isEmpty && source.windows.allSatisfy { (0...100).contains($0.remaining) }
        }) else { throw CLIError.invalid }

        let written = file.writtenAt.date
        asOf = now
        writtenAt = written
        ageSeconds = written <= now ? Int(now.timeIntervalSince(written)) : nil
        var counts: [String: Int] = [:]
        var rows: [Subscription] = []
        for source in file.sources {
            let provider = Self.providers.contains(source.provider) ? source.provider : "other"
            if let filter, filter != provider { continue }
            counts[provider, default: 0] += 1
            let id = "\(provider)-\(counts[provider]!)"
            let read = source.readAt?.date
            let age = read.flatMap { $0 <= written && written <= now ? Int(now.timeIntervalSince($0)) : nil }
            let error = source.error.map { ["auth", "setup", "limited", "network", "changed"].contains($0) ? $0 : "other" }

            // The app can write the file again without refreshing this source.
            func validity(_ reset: Snapshot.Epoch?, _ expiry: Snapshot.Epoch?, plan: Bool, measured: Bool = true) -> Status {
                if error != nil { return .error }
                guard let age else { return .unknown }
                if source.lastKnown == true || age > 20 * 60 || reset.map({ $0.date <= now }) == true || expiry.map({ $0.date <= now }) == true { return .stale }
                let needsExpiry = provider == "stepfun" || (provider == "qoder" && plan)
                if file.resultScoped != true || !measured || provider == "other" || (needsExpiry && expiry == nil) { return .unknown }
                return .ok
            }

            var labels: [String: Int] = [:]
            let windows = source.windows.map { item in
                let label = item.label
                labels[label, default: 0] += 1
                let index = labels[label]!
                let name = index == 1 ? label : "\(label)-\(index)"
                // Legacy MiMo exported 0% even for a zero denominator.
                let measured = item.measured ?? !(provider == "mimo" && item.remaining == 0)
                let state = validity(item.resetsAt, item.expiresAt, plan: item.id == "plan", measured: measured)
                return Window(name: name, status: state, remainingPercent: state == .ok ? item.remaining : nil,
                              resetsAt: item.resetsAt?.date, expiresAt: item.expiresAt?.date)
            }
            let balances = (source.balances ?? []).map { item in
                let state = validity(item.resetsAt, item.expiresAt, plan: item.kind == .included)
                return Balance(kind: item.kind, status: state, value: state == .ok ? item.value : nil, unit: item.unit,
                               resetsAt: item.resetsAt?.date, expiresAt: item.expiresAt?.date)
            }
            let states = windows.map(\.status) + balances.map(\.status)
            let status: Status = error != nil ? .error : .summarize(states, incomplete: source.partial != false)
            rows.append(Subscription(id: id, provider: provider, status: status, error: error,
                                     readAt: read, ageSeconds: age, windows: windows, balances: balances))
        }
        guard !rows.isEmpty else { throw CLIError.noMatch }
        subscriptions = rows
        status = .summarize(rows.map(\.status))
    }
}
