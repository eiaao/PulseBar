import Foundation

extension QuotaReport {
    enum Format { case human, text, json }

    func render(_ format: Format, interactive: Bool, width: Int = 80) throws -> String {
        switch format {
        case .json:
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try encoder.encode(self), as: UTF8.self)
        case .text:
            return subscriptions.map { $0.text(asOf: asOf) }.joined(separator: "\n")
        case .human:
            let terminal = Terminal(color: interactive, width: width)
            let age = ageSeconds.map { "\(span($0)) ago" } ?? "age unknown"
            let title = terminal.line([("PulseBar quota", .bold), (status.rawValue, status.style), ("snapshot \(age)", .dim)])
            let column = subscriptions.flatMap(\.windows).map { $0.name.count }.max() ?? 0
            let cards = subscriptions.map { $0.human(asOf: asOf, terminal: terminal, column: column) }
            return ([title] + cards).joined(separator: "\n\n")
        }
    }
}

// The Encodable subscription is the v1 JSON row. Both views use its masked values.
extension QuotaReport.Subscription {
    func text(asOf now: Date) -> String {
        var fields = [id]
        if status != .ok { fields.append(status.rawValue + (error.map { "=\($0)" } ?? "")) }
        if windows.contains(where: { $0.remainingPercent != nil }) { fields.append("left") }
        for window in windows {
            let value = window.remainingPercent.map { "\($0)%" } ?? window.status.rawValue
            fields.append("\(window.name)=\(value)")
            fields += timing(window.resetsAt, window.expiresAt, now, compact: true)
        }
        for amount in balances {
            let field = provider.fields(for: amount)
            fields.append("\(field.label)=\(field.value)")
            fields += timing(amount.resetsAt, amount.expiresAt, now, compact: true)
        }
        fields.append("age=" + (ageSeconds.map(span) ?? "unknown"))
        return fields.joined(separator: " ")
    }

    fileprivate func human(asOf now: Date, terminal: Terminal, column: Int) -> String {
        let number = id.dropFirst(provider.rawValue.count + 1)
        var heading: [Terminal.Field] = [("\(provider.name) #\(number)", .bold)]
        if status != .ok {
            heading.append((error.map { "ERROR \($0)" } ?? status.rawValue, status.style))
        }
        var lines: [String] = []
        let fields = balances.map(provider.fields)
        let longest = fields.map { $0.label.count }.max() ?? 0
        for (amount, field) in zip(balances, fields) {
            let times = timing(amount.resetsAt, amount.expiresAt, now, compact: false)
            if balances.count == 1, amount.kind == .total, amount.unit == .credits, let value = amount.value, times.isEmpty {
                heading.append(("\(value) credits", .bold))
                continue
            }
            let label = field.label.replacingOccurrences(of: "_", with: " ").capitalized
            let name = label.padding(toLength: longest, withPad: " ", startingAt: 0)
            lines.append(terminal.line([(name, .plain), (field.value, amount.status == .ok ? .bold : amount.status.style)]
                                       + times.map { ($0, .dim) }, indent: 2))
        }
        heading.append((ageSeconds.map { "read \(span($0)) ago" } ?? "age unknown", .dim))
        for window in windows {
            let name = window.name.padding(toLength: column, withPad: " ", startingAt: 0)
            let value = window.remainingPercent.map { String(format: "%3d%% left", $0) } ?? window.status.rawValue
            let times = timing(window.resetsAt, window.expiresAt, now, compact: false)
            let style: Terminal.Style = window.remainingPercent == 0 ? .red : window.status == .ok ? .bold : window.status.style
            lines.append(terminal.line([(name, .plain), (value, style)] + times.map { ($0, .dim) }, indent: 2, firstGap: 1))
        }
        if provider == .codex, status == .partial, balances.isEmpty {
            lines.append(terminal.line([("Credits unavailable", .dim), ("See quota --help", .dim)], indent: 2))
        }
        return ([terminal.line(heading)] + lines).joined(separator: "\n")
    }
}

private extension QuotaReport.Status {
    var style: Terminal.Style {
        switch self {
        case .ok: .plain
        case .error: .red
        default: .yellow
        }
    }
}

private struct Terminal {
    enum Style: Int { case plain = 0, bold = 1, dim = 2, red = 31, yellow = 33 }
    typealias Field = (String, Style)
    let color: Bool
    let width: Int

    // All fields are ASCII. Measure before styling, and wrap whole values with their units.
    func line(_ fields: [Field], indent: Int = 0, firstGap: Int = 2) -> String {
        var result = String(repeating: " ", count: indent)
        var used = indent
        for (index, field) in fields.enumerated() {
            let (text, style) = field
            if index > 0 {
                let gap = index == 1 ? firstGap : 2
                if used + gap + text.count > width {
                    used = indent + 2
                    result += "\n" + String(repeating: " ", count: used)
                } else {
                    used += gap
                    result += String(repeating: " ", count: gap)
                }
            }
            result += color && style != .plain ? "\u{1B}[\(style.rawValue)m\(text)\u{1B}[0m" : text
            used += text.count
        }
        return result
    }
}

private func timing(_ reset: Date?, _ expiry: Date?, _ now: Date, compact: Bool) -> [String] {
    var fields: [String] = []
    if let reset {
        if reset > now {
            fields.append((compact ? "reset=" : "reset in ") + span(Int(reset.timeIntervalSince(now))))
        } else {
            fields.append(compact ? "reset=passed" : "reset passed")
        }
    }
    if let expiry {
        if expiry > now {
            fields.append((compact ? "expires=" : "expires in ") + span(Int(expiry.timeIntervalSince(now))))
        } else {
            fields.append("expired")
        }
    }
    return fields
}

private func span(_ seconds: Int) -> String {
    if seconds >= 86400 { return "\(seconds / 86400)d\(seconds % 86400 / 3600)h" }
    if seconds >= 3600 { return "\(seconds / 3600)h\(seconds % 3600 / 60)m" }
    if seconds >= 60 { return "\(seconds / 60)m\(seconds % 60)s" }
    return "\(seconds)s"
}
