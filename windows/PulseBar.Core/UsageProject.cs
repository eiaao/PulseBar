using System.Security.Cryptography;
using System.Text;

namespace PulseBar;

/// 一次请求算在哪个项目里：目录的完整路径、没写目录、别的电脑同步来的（协议不传项目）。
/// Windows 的目录不分大小写，只是写法不同的算同一个项目；Linux 的照原样比较。
public sealed class UsageProject : IEquatable<UsageProject>
{
    /// 本机的日志没有写目录，例如 agy。
    public static readonly UsageProject Unknown = new(null);
    /// 别的电脑同步来的：协议不传项目。
    public static readonly UsageProject Remote = new(null);

    UsageProject(string? path) => Path = path;

    public static UsageProject Folder(string path) => new(Normalize(path));

    /// 项目目录的完整路径；没有目录的（未知、其他电脑）为空。
    public string? Path { get; }
    public bool IsRemote => ReferenceEquals(this, Remote);

    static StringComparer Comparer(string path) => IsWindows(path) ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
    public bool Equals(UsageProject? other) => ReferenceEquals(this, other) || Path is { } path && Comparer(path).Equals(path, other?.Path);
    public override bool Equals(object? other) => Equals(other as UsageProject);
    public override int GetHashCode() => Path is { } path ? Comparer(path).GetHashCode(path) : IsRemote ? 1 : 0;
    public override string ToString() => Path ?? (IsRemote ? "(remote)" : "(unknown)");

    static bool IsWindows(string path) => path.StartsWith(@"\\") || path.Length >= 2 && char.IsAsciiLetter(path[0]) && path[1] == ':' && (path.Length == 2 || path[2] is '\\' or '/');

    /// Windows 路径的写法归一：去掉 `\\?\` 前缀和末尾的分隔符，分隔符用反斜杠，盘符大写；`c:/` 是 `C:\`。WSL 里的 Linux 路径不动。
    static string Normalize(string path)
    {
        if (!IsWindows(path)) return path;
        path = path.Replace('/', '\\');
        if (path.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase)) path = @"\\" + path[8..];
        else if (path.StartsWith(@"\\?\")) path = path[4..];
        path = path.TrimEnd('\\');
        return path.Length < 2 || path[1] != ':' ? path : char.ToUpperInvariant(path[0]) + (path.Length == 2 ? @":\" : path[1..]);
    }

    /// Claude Code 建的工作树算在原项目里：`…/App/.claude/worktrees/fix/src` 就是 `…/App`。日志里写着空目录的，等于没写。
    public static string? Root(string? directory)
    {
        if (string.IsNullOrEmpty(directory)) return null;
        directory = Normalize(directory);
        var windows = IsWindows(directory);
        var cut = directory.IndexOf(windows ? @"\.claude\worktrees\" : "/.claude/worktrees/", windows ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal);
        return cut > 0 ? Normalize(directory[..cut]) : directory; // `D:\.claude\worktrees\x` 归到 `D:\`
    }

    /// 界面上的短名：路径的最后一段；几个项目重名时往上多带几段，直到分得清，例如 `shop\web` 和 `blog\web`。主目录写 `~`，盘根写 `C:\`。
    public static Dictionary<UsageProject, string> Names(IEnumerable<UsageProject> projects, string? home = null)
    {
        var user = Folder(home ?? Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
        Dictionary<UsageProject, string> names = [];
        List<(UsageProject Project, string[] Parts)> pending = [];
        foreach (var project in projects.Where(p => p.Path is not null).Distinct())
            if (project.Equals(user)) names[project] = "~";
            else pending.Add((project, project.Path!.Split(['\\', '/'], StringSplitOptions.RemoveEmptyEntries)));
        for (var depth = 1; pending.Count > 0; depth++)
        {
            // 只差大小写的也算重名，否则看不出区别。
            var groups = pending.GroupBy(item => string.Join(IsWindows(item.Project.Path!) ? '\\' : '/', item.Parts.TakeLast(depth)), StringComparer.OrdinalIgnoreCase).ToList();
            pending = [];
            foreach (var group in groups)
                foreach (var item in group)
                {
                    if (item.Parts.Length < depth || item.Project.Path!.EndsWith('\\')) names[item.Project] = item.Project.Path!; // 整条路径都用上了，或者是盘根
                    else if (group.Count() == 1) names[item.Project] = group.Key;
                    else pending.Add(item);
                }
        }
        return names;
    }

    /// 导出用的短名：界面上要写出整条路径才分得清的，改成最后一段加编号，例如 `repo (1)`、`repo (2)`，不把路径写进文件。
    public static Dictionary<UsageProject, string> ExportNames(IEnumerable<UsageProject> projects, string? home = null)
    {
        static string[] Parts(string path) => path.Split(['\\', '/'], StringSplitOptions.RemoveEmptyEntries);
        var names = Names(projects, home);
        foreach (var project in names.Keys.OrderBy(p => p.Path, StringComparer.Ordinal).ToList())
        {
            var parts = Parts(project.Path!);
            if (names[project] == "~" || parts.Length < 2 || Parts(names[project]).Length < parts.Length) continue;
            names[project] = Enumerable.Range(1, int.MaxValue).Select(n => $"{parts[^1]} ({n})").First(name => !names.ContainsValue(name));
        }
        return names;
    }
}

/// 一个项目在一段时间里的用量。
public sealed record UsageProjectRow(UsageProject Project, string? Name, UsageTotals Totals)
{
    public string Title => Project.Path is { } ? Name ?? "" : Project.IsRemote ? I18n.t("usage.project.remote") : I18n.t("usage.project.unknown");
    /// 悬停时的说明：完整路径，或者为什么没有项目。
    public string Tip => Project.Path is { } path ? path : Project.IsRemote ? I18n.t("usage.project.remoteHint") : I18n.t("usage.project.unknownHint");
}

public static partial class UsagePricing
{
    /// 价格表的指纹：存好的费用是按哪份价格算的，见 `UsageRollup`。价格一变就全部重算。
    public static string Fingerprint { get; } = Compute();

    static string Compute()
    {
        static string List(double[]? values) => values is null ? "" : string.Join(',', values);
        var table = string.Join('\n', prices.OrderBy(p => p.Key, StringComparer.Ordinal)
            .Select(p => $"{p.Key} {p.Value.input} {p.Value.output} {p.Value.read} {p.Value.write5m} {p.Value.write1h} {List(p.Value.@long)} {List(p.Value.later)} {p.Value.peak}"));
        return Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(table)))[..8];
    }
}
