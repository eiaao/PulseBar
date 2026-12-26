using System.Globalization;
using System.Text;

namespace PulseBar;

/// 导出的一行：某一天、某台电脑、某个来源、某种模型、某个项目的合计。电脑、来源的名字和界面上的一样。
/// `Model`：日志里没写的为空；`Project`：短名，不是路径，没有写目录的、别的电脑的为空。
public sealed record UsageExportRow(DateTime Day, string Device, string Source, string? Model, string? Project, UsageTotals Totals);

/// 用量导出成 CSV。格式见 docs/local-usage.md 第十五节，和 macOS 版写出相同的内容。
public static class UsageExport
{
    public static string[] Header => [.. new[] { "date", "device", "source", "model", "project", "input", "output", "cacheRead", "cacheWrite", "cost", "currency" }.Select(c => I18n.t("usage.export.column." + c))];

    public static string Day(DateTime day) => day.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);

    public static byte[] Csv(IEnumerable<UsageExportRow> rows, IEnumerable<string> header)
    {
        // 开头的 BOM 让 Excel 按 UTF-8 打开，否则中文是乱码。
        var csv = new StringBuilder("\uFEFF");
        void Line(IEnumerable<string> cells) => csv.AppendJoin(',', cells).Append("\r\n");
        Line(header.Select(Escaped));
        foreach (var (day, device, source, model, project, t) in rows)
        {
            // 一行只有一种模型，所以要么整行有价格，要么整行没有。没有价格就留空，写 0 会被当成免费。
            var priced = t.Unpriced == 0;
            Line([Day(day), Text(device), Text(source), Text(model ?? ""), Text(project ?? ""),
                .. new[] { t.Input, t.Output, t.CacheRead, t.CacheWrite }.Select(n => n.ToString(CultureInfo.InvariantCulture)),
                priced ? t.Cost.ToString("F6", CultureInfo.InvariantCulture) : "", priced ? "USD" : ""]);
        }
        return Encoding.UTF8.GetBytes(csv.ToString());
    }

    /// 表格软件会把这些字符开头的当成公式执行，前面加一个单引号。
    static string Text(string value) => Escaped(value is ['=' or '+' or '-' or '@', ..] ? "'" + value : value);

    static string Escaped(string value) => value.AsSpan().IndexOfAny(",\"\r\n\v\f\u0085\u2028\u2029") < 0 ? value : $"\"{value.Replace("\"", "\"\"")}\"";
}
