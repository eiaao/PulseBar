import Foundation
import SwiftUI

// MARK: - 用量快慢

struct PaceInfo: Equatable, Sendable {
    let expectedUsedPercent: Double
    let deltaPercent: Double
}

// MARK: - 界面选项

enum AppTab: String, CaseIterable, Identifiable {
    case quotas, usage

    var id: String { rawValue }

    @MainActor var title: String { t("popover.tab.\(rawValue)") }
}

enum UsageRange: String, CaseIterable, Identifiable {
    case today, sevenDays, thirtyDays

    var id: String { rawValue }

    @MainActor var title: String { t("usage.range.\(rawValue)") }

    var dayCount: Int {
        switch self {
        case .today: return 1
        case .sevenDays: return 7
        case .thirtyDays: return 30
        }
    }
}

/// 菜单栏上显示哪几个来源。
enum MenuBarWindow {
    static let sizes = 1...5

    /// 从 `start` 起取 `size` 个，末尾不够就从头补齐；总数不超过 `size` 时全部显示。
    static func indices(start: Int, size: Int, total: Int) -> [Int] {
        total <= size ? Array(0..<total) : (0..<size).map { (start + $0) % total }
    }

    /// 几组依次填进 `size` 个位置：放得下的组全部放上、固定不动；第一个放不下的组用剩下的位置，从 `start` 起取，它后面的组不显示。
    /// 所以后面的组再怎么轮换，也不会挤掉前面的。`rotating`：放不下的那组有几个，占几个位置。
    static func fill(_ groups: [Int], size: Int, start: Int) -> (picked: [(group: Int, index: Int)], rotating: (total: Int, size: Int)?) {
        var picked: [(group: Int, index: Int)] = []
        for (group, total) in groups.enumerated() where total > 0 {
            let free = size - picked.count
            picked += indices(start: start, size: free, total: total).map { (group, $0) }
            if total > free { return (picked, free > 0 ? (total, free) : nil) }
        }
        return (picked, nil)
    }
}

// MARK: - 日期格式

/// 日期和钟点都按 `calendar` 的时区写：它由“统计时区”决定，不一定是系统的。
enum DateText {
    /// `12/24`
    static func day(_ date: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.month, .day], from: date)
        return String(format: "%02d/%02d", parts.month!, parts.day!)
    }

    /// `14:05`
    static func time(_ date: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour!, parts.minute!)
    }

    /// `14:05:09`
    static func timeWithSeconds(_ date: Date, _ calendar: Calendar) -> String {
        time(date, calendar) + String(format: ":%02d", calendar.component(.second, from: date))
    }

    /// 按界面语言的习惯写。
    @MainActor static func localized(_ date: Date, _ style: Date.FormatStyle, _ calendar: Calendar) -> String {
        var style = style.locale(I18n.shared.locale)
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }
}

// MARK: - 数字格式

enum MetricFormat {
    /// 折算费用。全部没有价格时写“未定价”；只有部分有价格时加“+”，表示实际更高。
    @MainActor static func cost(_ totals: UsageTotals) -> String {
        if totals.unpricedTokens == 0 { return usd(totals.cost) }
        return totals.cost == 0 ? t("usage.unpriced") : usd(totals.cost) + "+"
    }

    static func usd(_ amount: Double) -> String {
        if amount == 0 { return "$0.00" }
        if amount < 0.01 { return "<$0.01" }
        if amount >= 1000 { return String(format: "$%.0f", amount) }
        return String(format: "$%.2f", amount)
    }

    static func axisUSD(_ amount: Double) -> String {
        if amount == 0 { return "$0" }
        if amount >= 1000 {
            let k = amount / 1000.0
            return k.truncatingRemainder(dividingBy: 1) == 0
                ? String(format: "$%.0fK", k)
                : String(format: "$%.1fK", k)
        }
        if amount >= 10 { return String(format: "$%.0f", amount) }
        return String(format: "$%.1f", amount)
    }

    static func tokens(_ count: Int) -> String {
        let value = Double(count)
        if value >= 1_000_000_000 { return String(format: "%.2fB", value / 1_000_000_000) }
        if value >= 1_000_000 { return String(format: "%.1fM", value / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fK", value / 1_000) }
        return "\(count)"
    }

    /// 刻度用，整数不带小数。
    static func axisTokens(_ value: Double) -> String {
        for (unit, name) in [(1e9, "B"), (1e6, "M"), (1e3, "K")] where value >= unit { return String(format: "%.3g", value / unit) + name }
        return String(format: "%g", value)
    }

    static func rpm(_ value: Double) -> String { String(format: "%.1f", value) }
    static func tpm(_ value: Double) -> String { tokens(Int(value.rounded())) }

    /// 0…1 写成一位小数，不进位：没有全部命中就不写 100%。
    static func hitRate(_ value: Double) -> String {
        value > 0 && value < 0.001 ? "<0.1%" : String(format: "%.1f%%", (value * 1000 + 1e-9).rounded(.down) / 10)
    }

    static func speed(_ tokensPerSecond: Double) -> String { String(format: tokensPerSecond < 100 ? "%.1f tok/s" : "%.0f tok/s", tokensPerSecond) }

    static func percent(_ value: Double) -> String {
        "\(Int(value.rounded()))%"
    }
}
