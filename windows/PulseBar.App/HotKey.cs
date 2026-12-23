using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Input;
using System.Windows.Interop;

namespace PulseBar;

/// 一个全局快捷键组合。`Key` 是 Windows 虚拟键码，`Modifiers` 是 RegisterHotKey 的修饰键位。
sealed record HotKey(int Key, int Modifiers)
{
    const int Alt = 1, Control = 2, Shift = 4, Win = 8;
    public static readonly HotKey Standard = new(0x50, Control | Alt);

    /// 用户录制的按键；不能当全局快捷键时为空。
    public static HotKey? Recorded(Key key, ModifierKeys pressed)
    {
        var modifiers = (pressed.HasFlag(ModifierKeys.Alt) ? Alt : 0) | (pressed.HasFlag(ModifierKeys.Control) ? Control : 0) | (pressed.HasFlag(ModifierKeys.Shift) ? Shift : 0) | (pressed.HasFlag(ModifierKeys.Windows) ? Win : 0);
        // 只带 Shift 的组合用来打字，只带 Alt 的用来开菜单，占用后别处就用不了。F 键可以单独用。
        return key is >= System.Windows.Input.Key.F1 and <= System.Windows.Input.Key.F24 || (modifiers & (Control | Win)) != 0 ? new(KeyInterop.VirtualKeyFromKey(key), modifiers) : null;
    }

    [System.Text.Json.Serialization.JsonIgnore]
    public string Title
    {
        get
        {
            var text = new StringBuilder();
            foreach (var (bit, name) in new[] { (Win, "Win"), (Control, "Ctrl"), (Alt, "Alt"), (Shift, "Shift") }) if ((Modifiers & bit) != 0) text.Append(name).Append(" + ");
            var c = (char)(Native.MapVirtualKeyW(Key, 2) & 0x7FFF);
            return text.Append(c > ' ' ? char.ToUpperInvariant(c).ToString() : KeyInterop.KeyFromVirtualKey(Key).ToString()).ToString();
        }
    }
}

static partial class Native
{
    [DllImport("user32")] public static extern int MapVirtualKeyW(int code, int type);
    [DllImport("user32", SetLastError = true)] public static extern bool RegisterHotKey(IntPtr hwnd, int id, int modifiers, int key);
    [DllImport("user32")] public static extern bool UnregisterHotKey(IntPtr hwnd, int id);
}

/// 向系统注册全局快捷键，整个程序只有一个；不监听其他按键。
sealed class HotKeyCenter : IDisposable
{
    const int NoRepeat = 0x4000, AlreadyRegistered = 1409;
    public static HotKeyCenter? Current { get; private set; }
    readonly AppState state;
    readonly HwndSource window = new(new HwndSourceParameters("PulseBar.HotKey") { WindowStyle = 0, Width = 0, Height = 0, ParentWindow = -3 });
    /// 没能注册成功的原因，显示在配置页。
    public Msg? Error { get; private set; }

    public HotKeyCenter(AppState state, Action press)
    {
        (this.state, Current) = (state, this);
        window.AddHook((IntPtr _, int message, IntPtr _, IntPtr _, ref bool handled) => { if (message == 0x312) { handled = true; press(); } return 0; });
        Resume();
    }

    Msg? Register(HotKey? key)
    {
        Native.UnregisterHotKey(window.Handle, 1);
        if (key is null || Native.RegisterHotKey(window.Handle, 1, key.Modifiers | NoRepeat, key.Key)) return null;
        var error = Marshal.GetLastPInvokeError();
        return error == AlreadyRegistered ? Msg.Of("hotkey.error.usedByOtherApp", ("shortcut", key.Title)) : Msg.Of("hotkey.error.failed", ("code", error));
    }

    /// 换快捷键并保存。注册不了就保持原来的，返回原因。
    public Msg? Set(HotKey? key)
    {
        if (Register(key) is { } failed) { Resume(); return failed; }
        (state.HotKey, Error) = (key, null);
        return null;
    }

    /// 录制时先停用，否则按下现在的组合会直接打开面板。
    public void Pause() => Register(null);
    public void Resume() => Error = Register(state.HotKey);
    public void Dispose() { Register(null); window.Dispose(); }
}
