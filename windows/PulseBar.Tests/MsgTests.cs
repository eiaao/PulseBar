using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.Data.Sqlite;
using static PulseBar.TestTools;

namespace PulseBar;

public sealed class MsgTests : ChineseTests
{
    /// 右边是 macOS 版 `LocalizedMessage.encoded` 的写法。
    [Fact] public void EncodedLikeMac()
    {
        Eq("原文", ((Msg)"MCP/中文+").Encoded, """{"key":"common.verbatim","params":{"text":"MCP/中文+"}}""");
        Eq("没有参数", Msg.Of("window.weekly").Encoded, """{"key":"window.weekly","params":{}}""");
        Eq("参数排序", Msg.Of("window.scoped.hours", ("name", "M3"), ("hours", 4)).Encoded, """{"key":"window.scoped.hours","params":{"hours":"4","name":"M3"}}""");
        foreach (var m in new Msg[] { "MCP", Msg.Of("window.weekly"), QuotaWindow.LabelFor(4 * 3600, Msg.Quoted("M3")), QuotaWindow.LabelFor(4 * 3600, Msg.Of("provider.minimax.modelName")) })
            Eq("读回来", $"{Msg.Decode(m.Encoded).Text} {Msg.Decode(m.Encoded).Encoded}", $"{m.Text} {m.Encoded}");
        Eq("旧版的原文", Msg.Decode("Access denied").Text, "Access denied");
    }

    [Fact] public void ShortNames()
    {
        Eq("缩短", new[] { QuotaWindow.LabelFor(5 * 3600, Msg.Quoted("MiniMax-M3")).Short.Text, Msg.Of("window.model.weekly", ("name", "Fable")).Short.Text, ((Msg)"MCP").Short.Text, QuotaWindow.LabelFor(4 * 3600).Short.Text }, new[] { "M3 5h", "Fable 周", "MCP", "4h" });
    }

    [Fact] public void SystemErrorsAreTranslated()
    {
        string Of(Action a) { try { a(); return "没有报错"; } catch (Exception e) { return Msg.From(e).Text; } }
        var dir = Temp();
        var file = Path.Combine(dir, "a");
        File.WriteAllText(file, "不是数据库，长度要够 SQLite 读出文件头来判断格式。");
        Eq("没有文件", Of(() => File.ReadAllText(Path.Combine(dir, "b"))), I18n.t("win.error.notFound"));
        Eq("没有目录", Of(() => File.ReadAllText(Path.Combine(dir, "c", "d"))), I18n.t("win.error.notFound"));
        Eq("没有权限", Of(() => File.ReadAllText(dir)), I18n.t("win.error.denied"));
        using (new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.None))
        {
            Eq("被占用", Of(() => File.ReadAllText(file)), I18n.t("win.error.inUse"));
            Eq("带上路径", Of(() => ProviderInfo.ReadFile(file)), I18n.t("error.file.unreadable", ("path", file), ("reason", I18n.t("win.error.inUse"))));
        }
        Eq("坏的数据库", Of(() => { using var db = Sql.Open(file); db.Run("CREATE TABLE t (a)"); }), I18n.t("error.usage.database", ("reason", I18n.t("win.error.corrupted"))));
        Eq("数据库被锁", Msg.From(new SqliteException("database is locked", 5)).Text, I18n.t("error.usage.database", ("reason", I18n.t("win.error.inUse"))));
        // 其他的用 Windows 自己的说明，不能露出 .NET 的内部代号。
        var other = Of(() => throw new IOException("IO_Internal_Code", unchecked((int)0x80070015)));
        Assert.DoesNotContain("IO_", other);
    }

    /// Windows 专有的词条：11 种语言齐全，占位符一致。
    [Fact] public void OwnStringsAreComplete()
    {
        var own = JsonSerializer.Deserialize<Dictionary<string, string[]>>(File.ReadAllText(Path.Combine(Repository(), "windows", "PulseBar.Core", "strings.json")))!;
        string Holes(string s) => string.Join(',', Regex.Matches(s, @"\{\w+\}").Select(m => m.Value).Order());
        foreach (var (key, texts) in own)
        {
            Assert.True(texts.Length == I18n.Languages.Length && texts.All(x => x.Length > 0), key);
            Assert.True(texts.All(x => Holes(x) == Holes(texts[0])), key);
        }
    }
}
