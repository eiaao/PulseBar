using System.Globalization;
using System.Reflection;
using System.Text.Json.Serialization;

namespace PulseBar;

/// 数据目录、登录项、凭据都用这个名字。只有实测自动更新时打包成别的名字，和正式的那份互不相干。
public static class App
{
    public static readonly string Name = typeof(App).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>().First(a => a.Key == "AppName").Value!;

    /// 实测自动更新和发布演练的安装名。这样的包装到谁的电脑上都会跑，不能读宿主和 WSL 的真实用量。
    public static bool Rehearsal(string appName) => appName is "PulseBarUpdateTest" or "PulseBarRehearsal";
}

/// 检查更新的开关和上次的结果，存在 settings.json。
public sealed class UpdateSettings
{
    /// 每天自动检查一次。
    public bool Automatic { get; set; } = true;
    /// 上次查成的时间，和当时的最新版。
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public DateTimeOffset? CheckedAt { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? Latest { get; set; }
}

/// 查更新和装更新的那一层；测试时换成假的。
public interface IUpdateEngine
{
    /// 只查，绝不下载。已是最新时返回空。
    Task<AppVersion?> Find();
    /// 下载并校验刚查到的那一版，进度是 0–100。
    Task Download(IProgress<int> progress);
    /// 等应用退出后换成下载好的那一版，再打开。
    void InstallAfterExit();
}

public enum UpdatePhase { Idle, Checking, Downloading, Installing }

/// 应用内更新。每天只查有没有新版；用户点了才下载、校验、安装并重启。
public sealed class AppUpdater(UpdateSettings settings, AppVersion current, IUpdateEngine engine, Action save, Action redraw, Action quit)
{
    DateTimeOffset? attemptedAt;

    public AppVersion Current => current;
    /// 演示：不联网，怎么触发都不查。
    public bool Demo { get; init; }
    public UpdatePhase Phase { get; private set; }
    /// 已下载的百分比；还没开始下载时为空。
    public int? Percent { get; private set; }
    /// 最近一次没查成的原因；查成了就清掉。
    public Msg? CheckFailure { get; private set; }
    /// 最近一次没装上的原因；再点一次就清掉。
    public Msg? InstallFailure { get; private set; }
    public DateTimeOffset? CheckedAt => settings.CheckedAt;
    /// 比现在用的新才有值。
    public AppVersion? Available => settings.Latest is { } text && AppVersion.Parse(text) is { } latest && latest.CompareTo(current) > 0 ? latest : null;
    public bool IsAutomatic => settings.Automatic;
    /// 某一版的发布页：更新说明，也能手动下载。
    public static string ReleasePage(AppVersion version) => "https://github.com/eiaao/PulseBar/releases/tag/v" + version.Text;

    /// 正在下载或安装时的说明。
    public string? ProgressText => Phase switch
    {
        UpdatePhase.Downloading => Percent is { } percent ? I18n.t("popover.update.downloading", ("percent", percent)) : I18n.t("popover.update.preparing"),
        UpdatePhase.Installing => I18n.t("popover.update.installing"),
        _ => null,
    };

    public Task SetAutomatic(bool on) { settings.Automatic = on; save(); redraw(); return CheckIfDue(DateTimeOffset.Now); }

    /// 巡检时调用：查成后隔一天再查，没查成隔一小时再试。
    public Task CheckIfDue(DateTimeOffset now) =>
        settings.Automatic && !(now - settings.CheckedAt < TimeSpan.FromDays(1)) && !(now - attemptedAt < TimeSpan.FromHours(1)) ? Check(now) : Task.CompletedTask;

    public async Task Check(DateTimeOffset now)
    {
        if (Phase != UpdatePhase.Idle || Demo) return;
        attemptedAt = now;
        Enter(UpdatePhase.Checking);
        try { Record(await engine.Find(), now); }
        catch (Exception e) { CheckFailure = Msg.From(e); }
        Enter(UpdatePhase.Idle);
    }

    /// 重新查一次再装，所以装的总是当时最新的那版。
    public async Task Install(DateTimeOffset now)
    {
        if (Phase != UpdatePhase.Idle || Demo) return;
        (InstallFailure, Percent) = (null, null);
        Enter(UpdatePhase.Downloading);
        try
        {
            var found = await engine.Find();
            Record(found, now);
            if (found is not null)
            {
                await engine.Download(new Progress<int>(p => { if (Phase == UpdatePhase.Downloading) { Percent = p; redraw(); } }));
                Enter(UpdatePhase.Installing);
                engine.InstallAfterExit();
                quit();
                return;
            }
        }
        catch (Exception e) { InstallFailure = Msg.From(e); }
        Enter(UpdatePhase.Idle);
    }

    /// 退出后没换成，旧版又被打开了。
    public void NotReplaced(AppVersion target) { if (target.CompareTo(current) > 0) InstallFailure = Msg.Of("win.update.notReplaced"); }

    void Enter(UpdatePhase phase) { Phase = phase; redraw(); }

    void Record(AppVersion? found, DateTimeOffset now) { (settings.Latest, settings.CheckedAt, CheckFailure) = (found?.Text, now, null); save(); }
}

/// `1.2.3` 或 `v1.2.3`。
public sealed record AppVersion(string Text) : IComparable<AppVersion>
{
    int[] parts = [];

    /// 认不出来的写法返回空。
    public static AppVersion? Parse(string tag)
    {
        var text = tag.StartsWith('v') ? tag[1..] : tag;
        List<int> parts = [];
        foreach (var part in text.Split('.'))
            if (int.TryParse(part, NumberStyles.None, CultureInfo.InvariantCulture, out var number)) parts.Add(number); else return null;
        while (parts.Count > 0 && parts[^1] == 0) parts.RemoveAt(parts.Count - 1); // 1.2 和 1.2.0 是同一个版本
        return new(text) { parts = [.. parts] };
    }

    public int CompareTo(AppVersion? other) => other is null ? 1 : parts.AsSpan().SequenceCompareTo(other.parts);
}
