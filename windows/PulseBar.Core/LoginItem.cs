using System.Runtime.Versioning;
using Microsoft.Win32;

namespace PulseBar;

public enum LoginStatus { Off, On, /* 登记过，但用户在 Windows 里关掉了 */ Blocked }

/// 系统的登录项。测试和演示里换成假的，不动这台电脑的登录项。
public interface ILoginService
{
    LoginStatus Status { get; }
    void Register();
    void Unregister();
}

/// 登录时打开。不另存设置：开没开以系统为准，用户可能在 Windows 设置里关掉。
public sealed class LoginItem
{
    readonly ILoginService service;
    public LoginStatus Status { get; private set; }
    public Msg? Problem { get; private set; }

    public LoginItem(ILoginService service) { this.service = service; Refresh(); }

    /// 返回变没变。
    public bool Refresh()
    {
        var before = Status;
        try { Status = service.Status; }
        catch (Exception e) when (Expected(e)) { (Status, Problem) = (LoginStatus.Off, Msg.From(e)); }
        return Status != before;
    }

    public void Set(bool on)
    {
        Problem = null;
        try { if (on) service.Register(); else service.Unregister(); }
        catch (Exception e) when (Expected(e)) { Problem = Msg.From(e); }
        Refresh();
    }

    static bool Expected(Exception e) => e is UnauthorizedAccessException or IOException or System.Security.SecurityException;
}

/// 当前用户的 `Run` 注册表项，不需要管理员权限。`root` 只有测试会换。
[SupportedOSPlatform("windows")]
public sealed class RunKeyLogin(string executable, string root = @"Software\Microsoft\Windows\CurrentVersion") : ILoginService
{
    const string Name = "PulseBar";
    readonly string command = $"\"{executable}\"";

    /// 登记的是别处的 PulseBar（解压到了新目录）也算没开：登录时打开的不是这一个。
    public LoginStatus Status
    {
        get
        {
            using var run = Registry.CurrentUser.OpenSubKey(root + @"\Run");
            if (!command.Equals(run?.GetValue(Name) as string, StringComparison.OrdinalIgnoreCase)) return LoginStatus.Off;
            // 用户在 Windows 设置或任务管理器里关掉时，Run 里的还在，另在这里记一笔：第一个字节是单数就是关掉了。
            using var approved = Registry.CurrentUser.OpenSubKey(root + @"\Explorer\StartupApproved\Run");
            return approved?.GetValue(Name) is byte[] { Length: > 0 } state && state[0] % 2 == 1 ? LoginStatus.Blocked : LoginStatus.On;
        }
    }

    public void Register()
    {
        using var run = Registry.CurrentUser.CreateSubKey(root + @"\Run");
        run.SetValue(Name, command);
    }

    public void Unregister()
    {
        using var run = Registry.CurrentUser.OpenSubKey(root + @"\Run", writable: true);
        run?.DeleteValue(Name, throwOnMissingValue: false);
    }
}
