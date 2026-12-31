using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace PulseBar;

/// UserPath retains the original spelling, quotes, empty entries and unexpanded variables.
sealed record CommandPath(string? UserPath, string? Owner);
interface ICommandEnvironment
{
    CommandPath Read();
    string MachinePath { get; }
    string ProcessPath { get; }
    void Write(CommandPath before, CommandPath after);
}

sealed class CliRegistration(string appDirectory, ICommandEnvironment? environment)
{
    public static CliRegistration Current() => new(AppContext.BaseDirectory, new WindowsCommandEnvironment());
    readonly string directory = Path.Combine(appDirectory, "cli");
    public string Executable => Path.Combine(directory, "pulsebar.exe");
    public bool Available => environment != null;
    public Msg? Problem { get; private set; }

    static bool Expected(Exception e) => e is IOException or UnauthorizedAccessException or System.Security.SecurityException or ArgumentException;
    static string[] Parts(string? path) => path?.Split(';') ?? [];
    static string Expanded(string part) => Path.TrimEndingDirectorySeparator(Environment.ExpandEnvironmentVariables(part.Trim().Trim('"')));
    bool Ours(string? path) => string.Equals(path, directory, StringComparison.OrdinalIgnoreCase);

    public bool Registered
    {
        get
        {
            try
            {
                return environment?.Read() is { } path && Ours(path.Owner) && Parts(path.UserPath).Contains(path.Owner);
            }
            catch (Exception e) when (Expected(e)) { Problem = Msg.Of("win.cli.failed"); return false; }
        }
    }

    public void Set(bool register)
    {
        if (environment == null) return;
        Problem = null;
        try
        {
            var before = environment.Read();
            var parts = Parts(before.UserPath);
            if (!register)
            {
                // 只撤回本应用加的那一个原文条目。不接管等价路径、其他安装或用户手工添加的目录。
                if (!Ours(before.Owner)) return;
                if (parts.Count(p => p == before.Owner) != 1) { Problem = Msg.Of("win.cli.conflict"); return; }
                var kept = parts.Where(p => p != before.Owner).ToArray();
                environment.Write(before, new(kept.Length == 0 ? null : string.Join(';', kept), null));
                return;
            }
            if (!File.Exists(Executable) || directory.Contains(';')) { Problem = Msg.Of("win.cli.failed"); return; }
            if (Ours(before.Owner) && parts.Contains(before.Owner)) return;
            // 当前进程仍保留启动时的 PATH。撤销后重新注册时，本进程中残留的旧项不算冲突。
            var paths = parts.Concat(Parts(environment.MachinePath)).Select(Expanded);
            if (paths.Any(p => Ours(p) || HasCommand(p)) ||
                Parts(environment.ProcessPath).Select(Expanded).Any(p => !Ours(p) && HasCommand(p))) { Problem = Msg.Of("win.cli.conflict"); return; }
            var path = before.UserPath is null or "" ? directory : before.UserPath + ";" + directory;
            environment.Write(before, new(path, directory));
        }
        catch (Exception e) when (Expected(e)) { Problem = Msg.Of("win.cli.failed"); }
    }

    static bool HasCommand(string path)
    {
        // 不探测网络路径（尤其是 WSL）。始终追加到用户 PATH 末尾，已有命令仍优先。
        if (!Path.IsPathFullyQualified(path) || path.StartsWith(@"\\") || path.StartsWith("//")) return false;
        return new[] { ".exe", ".cmd", ".bat", ".com", ".ps1" }.Any(ext => File.Exists(Path.Combine(path, "pulsebar" + ext)));
    }
}

/// 只写当前用户。保留 REG_EXPAND_SZ 中的 %变量%，避免 setx 截断或展开 PATH。
sealed class WindowsCommandEnvironment : ICommandEnvironment
{
    static string Key => @"Software\" + App.Name;
    const string Marker = "CliPath";

    public CommandPath Read()
    {
        using var user = Registry.CurrentUser.OpenSubKey("Environment");
        using var app = Registry.CurrentUser.OpenSubKey(Key);
        var raw = user?.GetValue("Path", null, RegistryValueOptions.DoNotExpandEnvironmentNames);
        if (raw is not (null or string)) throw new IOException();
        return new((string?)raw, app?.GetValue(Marker) as string);
    }

    public string MachinePath => Environment.GetEnvironmentVariable("PATH", EnvironmentVariableTarget.Machine) ?? "";
    public string ProcessPath => Environment.GetEnvironmentVariable("PATH") ?? "";

    public void Write(CommandPath before, CommandPath after)
    {
        using var user = Registry.CurrentUser.CreateSubKey("Environment");
        using var app = Registry.CurrentUser.CreateSubKey(Key);
        if (Read() != before) throw new IOException();
        var kind = before.UserPath == null ? RegistryValueKind.ExpandString : user.GetValueKind("Path");
        if (after.Owner != null) app.SetValue(Marker, after.Owner);
        try
        {
            if (after.UserPath == null) user.DeleteValue("Path", false);
            else user.SetValue("Path", after.UserPath, kind);
        }
        catch
        {
            if (before.Owner == null) app.DeleteValue(Marker, false);
            else app.SetValue(Marker, before.Owner);
            throw;
        }
        if (after.Owner == null) app.DeleteValue(Marker, false);
        // WM_SETTINGCHANGE 让资源管理器随后启动的终端继承新 PATH。已经运行的终端需完全退出。
        SendMessageTimeout(new IntPtr(0xffff), 0x001A, IntPtr.Zero, "Environment", 2, 1000, out _);
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr SendMessageTimeout(IntPtr window, uint message, IntPtr wParam, string lParam, uint flags, uint timeout, out IntPtr result);
}
