using System.Runtime.CompilerServices;
using System.Text.Json;

namespace PulseBar;

/// 界面语言是全局的，测试按中文核对，所以不并行。
[CollectionDefinition("language", DisableParallelization = true)] public sealed class LanguageCollection;

[Collection("language")]
public abstract class ChineseTests : IDisposable
{
    protected ChineseTests() => I18n.Use("zh-CN");
    public virtual void Dispose() { TestTools.Clean(); GC.SuppressFinalize(this); }
}

static class TestTools
{
    public static readonly DateTimeOffset now = DateTimeOffset.FromUnixTimeSeconds(1_800_000_000);
    public static JsonElement J(string s) => JsonDocument.Parse(s).RootElement;
    public static DateTimeOffset? Iso(string s) => DateTimeOffset.Parse(s);
    public static QuotaWindow? W(ProviderSnapshot s, string id) => s.Windows.FirstOrDefault(w => w.Id == id);

    static readonly string root = Path.Combine(Path.GetTempPath(), "pulsebar-tests-" + Guid.NewGuid().ToString("N")[..8]);
    public static string Temp() { var d = Path.Combine(root, Guid.NewGuid().ToString("N")[..8]); Directory.CreateDirectory(d); return d; }
    public static void Clean() { if (Directory.Exists(root)) Directory.Delete(root, true); }

    /// 添加、移除来源以后，历史库在后台写，应用里没有人等。写入是排队的：再排一次，轮到时前面的都写完、关掉文件了，临时目录才删得掉。
    /// 要在界面线程上等。
    public static Task HistoryWritten(AppState state) => ((ISyncHost)state).History(_ => true);

    /// 仓库根目录，用来和 macOS 版的源码、词条对照。
    public static string Repository([CallerFilePath] string here = "") => Path.GetFullPath(Path.Combine(Path.GetDirectoryName(here)!, "..", ".."));

    /// 按显示出来的内容比较，列表逐项比，小数取 4 位。
    public static void Eq(string what, object? got, object? want)
    {
        static string S(object? o) => o is string s ? s : o is System.Collections.IEnumerable e ? "[" + string.Join(", ", e.Cast<object?>().Select(S)) + "]" : o is double d ? Math.Round(d, 4).ToString() : o?.ToString() ?? "null";
        Assert.True(S(got) == S(want), $"{what}\n  得到 {S(got)}\n  应为 {S(want)}");
    }

    public static void Throws(string what, Action action, string contains = "") => Assert.True(Assert.ThrowsAny<MsgException>(action).Msg.Text.Contains(contains), what);
}
