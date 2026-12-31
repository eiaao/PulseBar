import Foundation

extension QuotaReport {
    enum Format { case human, text, json }

    func render(_ format: Format, interactive: Bool) throws -> String {
        if format == .json {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(self), as: UTF8.self)
        }
        let human = format == .human
        func color(_ text: String, _ code: Int) -> String {
            human && interactive ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
        }
        func timing(_ reset: Date?, _ expiry: Date?) -> String {
            var result = ""
            if let reset {
                result += reset > asOf ? " (reset in \(span(Int(reset.timeIntervalSince(asOf)))))" : " (reset passed)"
            } else if expiry == nil && human {
                result += " (reset unknown)"
            }
            if let expiry {
                result += expiry > asOf ? " (expires in \(span(Int(expiry.timeIntervalSince(asOf)))))" : " (expired)"
            }
            return result
        }
        var lines = human ? ["PulseBar quota · snapshot age \(ageSeconds.map(span) ?? "unknown") · \(status.rawValue)"] : []
        for row in subscriptions {
            var parts = [color(row.id, 1)]
            if human || row.status != .ok {
                let state = row.status.rawValue + (row.error.map { "=\($0)" } ?? "")
                parts.append(color(state, row.status == .ok ? 32 : 33))
            }
            for window in row.windows {
                var value = window.status.rawValue
                if let left = window.remainingPercent {
                    value = "\(left)% left"
                    if human && interactive {
                        let fill = left / 10
                        let bar = String(repeating: "█", count: fill) + String(repeating: "░", count: 10 - fill)
                        value = color("\(bar) \(value)", left == 0 ? 31 : 36)
                    }
                }
                parts.append("\(window.name)=\(value)" + timing(window.resetsAt, window.expiresAt))
            }
            for balance in row.balances {
                let value = balance.value?.description ?? balance.status.rawValue
                let label = balance.kind == .total ? "balance" : balance.kind.rawValue
                let time = balance.resetsAt != nil || balance.expiresAt != nil ? timing(balance.resetsAt, balance.expiresAt) : ""
                parts.append("\(label)=\(value) \(balance.unit.rawValue)" + time)
            }
            parts.append("age=" + (row.ageSeconds.map(span) ?? "unknown"))
            lines.append(parts.joined(separator: human ? "  " : " "))
        }
        return lines.joined(separator: "\n")
    }
}

private func span(_ seconds: Int) -> String {
    if seconds >= 86400 { return "\(seconds / 86400)d\(seconds % 86400 / 3600)h" }
    if seconds >= 3600 { return "\(seconds / 3600)h\(seconds % 3600 / 60)m" }
    if seconds >= 60 { return "\(seconds / 60)m\(seconds % 60)s" }
    return "\(seconds)s"
}
