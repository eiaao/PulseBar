import Foundation

/// 导出的一行：某一天、某台电脑、某个来源、某种模型、某个项目的合计。
struct UsageExportRow: Equatable, Sendable {
    /// 当地零点。
    let day: Date
    /// 电脑、来源的名字，和界面上的一样。
    let device: String
    let source: String
    /// 日志里没写的为 nil。
    let model: String?
    /// 项目短名，不是路径。没有写目录的、别的电脑的为 nil。
    let project: String?
    let totals: UsageTotals
}

/// 用量导出成 CSV。格式见 docs/local-usage.md 第十五节，Windows 版要写出相同的内容。
enum UsageExport {
    @MainActor static var header: [String] {
        ["date", "device", "source", "model", "project", "input", "output", "cacheRead", "cacheWrite", "cost", "currency"].map { t("usage.export.column.\($0)") }
    }

    static func csv(_ rows: [UsageExportRow], header: [String], timeZone: TimeZone) -> Data {
        let day = Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()
        let lines = [header.map(escaped)] + rows.map { row in
            let t = row.totals
            // 一行只有一种模型，所以要么整行有价格，要么整行没有。没有价格就留空，写 0 会被当成免费。
            let isPriced = t.unpricedTokens == 0
            return [row.day.formatted(day)] + [row.device, row.source, row.model ?? "", row.project ?? ""].map(text)
                + [t.input, t.output, t.cacheRead, t.cacheWrite].map(String.init)
                + [isPriced ? String(format: "%.6f", t.cost) : "", isPriced ? "USD" : ""]
        }
        // 开头的 BOM 让 Excel 按 UTF-8 打开，否则中文是乱码。
        return Data(("\u{FEFF}" + lines.map { $0.joined(separator: ",") + "\r\n" }.joined()).utf8)
    }

    /// 表格软件会把这些字符开头的当成公式执行，前面加一个单引号。
    private static func text(_ value: String) -> String {
        escaped(value.first.map("=+-@".contains) == true ? "'" + value : value)
    }

    private static func escaped(_ value: String) -> String {
        value.contains { ",\"".contains($0) || $0.isNewline } ? "\"\(value.replacing("\"", with: "\"\""))\"" : value
    }
}
