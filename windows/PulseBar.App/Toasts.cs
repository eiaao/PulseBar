using System.IO;
using System.Runtime.InteropServices;
using System.Security;
using System.Windows.Media;
using Microsoft.Win32;

namespace PulseBar;

/// 用 Windows 通知中心发通知。引用 Windows SDK 的投影要多带二十多 MB，这里只声明用到的几个接口。
/// 不打开提醒就不登记、也不碰通知中心。
sealed class ToastNotifier(string directory) : INotifier
{
    static string AppId => App.Name;
    static string KeyPath => @"Software\Classes\AppUserModelId\" + AppId;
    /// 还没发过通知时查不到这个应用的设置，这时只看系统的总开关。
    const int NotFound = unchecked((int)0x80070490);

    public bool IsAllowed
    {
        get
        {
            try { return Toasts.Notifier(AppId).Setting() == 0; }
            catch (COMException e) when (e.HResult == NotFound)
            {
                return Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\PushNotifications", "ToastEnabled", 1) is not 0;
            }
        }
    }

    /// 开始菜单快捷方式不带通知用的标识，通知上的名字和图标要写在这里。
    public bool Register()
    {
        var icon = Path.Combine(directory, "alert-icon.png");
        File.WriteAllBytes(icon, Tray.Render(64, null, Colors.Transparent, true));
        using var key = Registry.CurrentUser.CreateSubKey(KeyPath);
        key.SetValue("DisplayName", "PulseBar");
        key.SetValue("IconUri", icon);
        return IsAllowed;
    }

    public static void Unregister() => Registry.CurrentUser.DeleteSubKeyTree(KeyPath, throwOnMissingSubKey: false);

    public Task Send(string title, string body)
    {
        Toasts.Notifier(AppId).Show(Toasts.Create(title, body));
        return Task.CompletedTask;
    }
}

/// 演示和测试实例用的：什么都不发。
sealed class SilentNotifier : INotifier
{
    public bool IsAllowed => true;
    public bool Register() => true;
    public Task Send(string title, string body) => Task.CompletedTask;
}

/// 演示和测试实例用的：只记在内存里，不碰这台电脑的登录项。
sealed class MemoryLogin : ILoginService
{
    public LoginStatus Status { get; private set; }
    public void Register() => Status = LoginStatus.On;
    public void Unregister() => Status = LoginStatus.Off;
}

/// Windows.UI.Notifications 里用到的几个。.NET 不再支持 IInspectable 接口，前三个方法要自己占位。
static class Toasts
{
    [ComImport, Guid("50AC103F-D235-4598-BBEF-98FE4D1A3AD4"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IManager { void GetIids(); void GetRuntimeClassName(); void GetTrustLevel(); void CreateNotifier(); [return: MarshalAs(UnmanagedType.Interface)] INotifier CreateNotifierWithId(IntPtr id); }

    [ComImport, Guid("75927B93-03F3-41EC-91D3-6E5BAC1B38E7"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface INotifier { void GetIids(); void GetRuntimeClassName(); void GetTrustLevel(); void Show(IToast toast); void Hide(IToast toast); int Setting(); }

    [ComImport, Guid("04124B20-82C6-4229-B109-FD9ED4662B53"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IFactory { void GetIids(); void GetRuntimeClassName(); void GetTrustLevel(); IToast Create(IXml content); }

    [ComImport, Guid("997E2675-059E-4E60-8B06-1760917C8B80"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IToast;

    [ComImport, Guid("F7F3A506-1E87-42D6-BCFB-B8C809FA5494"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IXml;

    [ComImport, Guid("6CD0E74E-EE65-4489-9EBF-CA43E87BA637"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IXmlIO { void GetIids(); void GetRuntimeClassName(); void GetTrustLevel(); void LoadXml(IntPtr xml); }

    [DllImport("combase", CharSet = CharSet.Unicode, PreserveSig = false)] static extern void WindowsCreateString(string text, int length, out IntPtr handle);
    [DllImport("combase")] static extern int WindowsDeleteString(IntPtr handle);
    [DllImport("combase", PreserveSig = false)] static extern void RoGetActivationFactory(IntPtr name, in Guid id, [MarshalAs(UnmanagedType.IUnknown)] out object factory);
    [DllImport("combase", PreserveSig = false)] static extern void RoActivateInstance(IntPtr name, [MarshalAs(UnmanagedType.IUnknown)] out object instance);

    static T With<T>(string text, Func<IntPtr, T> use)
    {
        WindowsCreateString(text, text.Length, out var handle);
        try { return use(handle); } finally { WindowsDeleteString(handle); }
    }

    static T Factory<T>(string name) => With(name, h => { RoGetActivationFactory(h, typeof(T).GUID, out var factory); return (T)factory; });

    public static INotifier Notifier(string appId) => With(appId, Factory<IManager>("Windows.UI.Notifications.ToastNotificationManager").CreateNotifierWithId);

    /// 第一行是标题，正文里每家一行。
    public static IToast Create(string title, string body)
    {
        var xml = With("Windows.Data.Xml.Dom.XmlDocument", h => { RoActivateInstance(h, out var instance); return instance; });
        With($"<toast><visual><binding template=\"ToastGeneric\"><text>{SecurityElement.Escape(title)}</text><text>{SecurityElement.Escape(body)}</text></binding></visual></toast>", h => { ((IXmlIO)xml).LoadXml(h); return 0; });
        return Factory<IFactory>("Windows.UI.Notifications.ToastNotification").Create((IXml)xml);
    }
}
