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
        let machine: Machine?
        let readAt: Epoch?
        let error: String?
        let partial: Bool?
        let partialReason: String?
        let lastKnown: Bool?
        let windows: [Window]
        let balances: [Balance]?
        let localCredits: LocalCredits?
    }

    struct LocalCredits: Decodable {
        let machine: Machine?
        let readAt: Epoch
        let value: Decimal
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

/// An anonymous ID, stable across snapshots, and the alias the user chose for scripts, if any.
struct Machine: Codable {
    let id: String
    let local: Bool
    let alias: String?

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        local = try fields.decode(Bool.self, forKey: .local)
        alias = try fields.decodeIfPresent(String.self, forKey: .alias)
        guard id.wholeMatch(of: /[a-z]+-[0-9a-f]{6}/) != nil, alias.map(Self.isValid) != false else { throw CLIError.invalid }
    }
}

private extension Machine {
    /// One printable line of at most 32 Unicode scalars, as the app writes it.
    static func isValid(_ alias: String) -> Bool {
        (1...32).contains(alias.unicodeScalars.count) && alias.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}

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
        enum CodingKeys: CodingKey { case name, status, remainingPercent, resetsAt, expiresAt }
        let name: String
        let title: String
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
        /// Present only when the credits and windows came from different readings.
        var readAt: Date?
        /// Present only when this amount came from a different machine than the subscription.
        var machine: Machine?
    }

    // Display hints only. A reason cannot change the validity of a value or
    // override an older snapshot's partial flag.
    enum PartialReason: String {
        case resetCredits = "reset_credits", resetExpiry = "reset_expiry", amountScope = "amount_scope", remoteAmounts = "remote_amounts"
        case included, amount, display, note
        case unspecified, unverified
    }

    struct Subscription: Encodable {
        enum CodingKeys: CodingKey { case id, provider, status, error, unknownReason, machine, readAt, ageSeconds, windows, balances }
        let id: String
        let provider: Service
        let status: Status
        let reason: PartialReason?
        let unknownReason: String?
        @Nullable var error: String?
        /// Where the windows, balances and error came from. Null in older snapshots.
        @Nullable var machine: Machine?
        @Nullable var readAt: Date?
        @Nullable var ageSeconds: Int?
        let windows: [Window]
        let balances: [Balance]

        fileprivate init(_ source: Snapshot.Source, provider: Service, number: Int, written: Date, scoped: Bool, now: Date) {
            self.provider = provider
            id = "\(provider.rawValue)-\(number)"
            let read = source.readAt?.date
            func ageOf(_ date: Date?) -> Int? {
                date.flatMap { $0 <= written && written <= now ? Int(now.timeIntervalSince($0)) : nil }
            }
            let age = ageOf(read)
            let error = source.error.map { ["auth", "setup", "limited", "network", "changed"].contains($0) ? $0 : "other" }

            // The app can write the file again without refreshing this source.
            func validity(_ reset: Snapshot.Epoch?, _ expiry: Snapshot.Epoch?, plan: Bool, measured: Bool = true, creditRead: Date? = nil) -> Status {
                if error != nil { return .error }
                guard let age = ageOf(creditRead ?? read) else { return .unknown }
                if (creditRead == nil && source.lastKnown == true) || age > 20 * 60 || reset.map({ $0.date <= now }) == true || expiry.map({ $0.date <= now }) == true { return .stale }
                let needsExpiry = provider == .stepfun || (provider == .qoder && plan)
                if !scoped || !measured || provider == .other || (needsExpiry && expiry == nil) { return .unknown }
                return .ok
            }

            func numbered(_ label: String, in labels: inout [String: Int]) -> String {
                let index = (labels[label] ?? 0) + 1
                labels[label] = index
                return index == 1 ? label : "\(label)-\(index)"
            }
            var names: [String: Int] = [:], titles: [String: Int] = [:], pools: [Substring: Int] = [:]
            let windows = source.windows.enumerated().map { offset, item in
                let period = item.label
                let name = numbered(period, in: &names) // v1 JSON names count periods, independent of the pool.
                let title = provider.windowTitle(id: item.id, period: period, number: offset + 1, pools: &pools)
                // Legacy MiMo exported 0% even for a zero denominator.
                let measured = item.measured ?? !(provider == .mimo && item.remaining == 0)
                let state = validity(item.resetsAt, item.expiresAt, plan: item.id == "plan", measured: measured)
                return Window(name: name, title: numbered(title, in: &titles), status: state, remainingPercent: state == .ok ? item.remaining : nil,
                              resetsAt: item.resetsAt?.date, expiresAt: item.expiresAt?.date)
            }
            var balances = (source.balances ?? []).map { item in
                let state = validity(item.resetsAt, item.expiresAt, plan: item.kind == .included)
                return Balance(kind: item.kind, status: state, value: state == .ok ? item.value : nil, unit: item.unit,
                               resetsAt: item.resetsAt?.date, expiresAt: item.expiresAt?.date)
            }
            if let credits = source.localCredits {
                let date = credits.readAt.date
                let state = validity(nil, nil, plan: false, creditRead: date)
                balances.append(Balance(kind: .total, status: state, value: state == .ok ? credits.value : nil, unit: .credits,
                                        resetsAt: nil, expiresAt: nil, readAt: date, machine: credits.machine))
            }
            let states = windows.map(\.status) + balances.map(\.status)
            status = error != nil ? .error : .summarize(states, incomplete: source.partial != false)
            if status == .partial && source.partial != false {
                reason = source.partial == nil ? .unverified : source.partialReason.flatMap(PartialReason.init) ?? .unspecified
            } else if status == .unknown, states.isEmpty, source.partial == true, provider == .deepseek || provider == .codex {
                reason = source.partialReason.flatMap(PartialReason.init)
            } else {
                reason = nil // Item-level stale/unknown fields already identify the affected value.
            }
            unknownReason = status == .unknown ? reason?.rawValue : nil
            self.error = error
            machine = source.machine
            readAt = read
            ageSeconds = age
            self.windows = windows
            self.balances = balances
        }
    }

    let version = 1
    let asOf, writtenAt: Date
    @Nullable var ageSeconds: Int?
    let status: Status
    let subscriptions: [Subscription]

    init(data: Data, provider filter: String?, now: Date) throws {
        let file = try JSONDecoder().decode(Snapshot.self, from: data)
        guard file.version == 1, file.sources.allSatisfy({ source in
            !source.id.isEmpty && !source.provider.isEmpty && source.windows.allSatisfy { (0...100).contains($0.remaining) }
                && (source.localCredits == nil || (source.provider == "codex" && source.balances?.isEmpty != false))
        }) else { throw CLIError.invalid }

        let written = file.writtenAt.date
        asOf = now
        writtenAt = written
        ageSeconds = written <= now ? Int(now.timeIntervalSince(written)) : nil
        var counts: [Service: Int] = [:]
        var rows: [Subscription] = []
        for source in file.sources {
            let provider = Service(rawValue: source.provider) ?? .other
            if let filter, filter != provider.rawValue { continue }
            counts[provider, default: 0] += 1
            rows.append(Subscription(source, provider: provider, number: counts[provider]!, written: written,
                                     scoped: file.resultScoped == true, now: now))
        }
        guard !rows.isEmpty else { throw CLIError.noMatch }
        subscriptions = rows
        status = .summarize(rows.map(\.status))
    }
}
