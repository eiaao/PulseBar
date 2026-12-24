using System.ComponentModel;
using System.IO;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Windows;
using System.Windows.Controls;
using static PulseBar.I18n;

namespace PulseBar;

/// 设置 → 设备：开关同步、同步码、本机地址，和现在连着的电脑。
sealed partial class SettingsWindow
{
    Msg? syncError;
    bool syncBusy;

    (string, FrameworkElement?, FrameworkElement?, List<UIElement?>) DevicesPane()
    {
        var sync = state.Sync;
        List<UIElement?> groups = [];
        if ((syncError ?? sync.Problem) is { } problem) groups.Add(Warning(problem.Text));
        if (sync.IsOn) Running(groups); else Off(groups);
        foreach (var group in groups.OfType<UIElement>()) group.IsEnabled = !syncBusy;
        return (t("devices.subtitle"), null, null, groups);
    }

    void Off(List<UIElement?> groups)
    {
        var start = Controls.Push(t("devices.start"), () => Attempt(() => state.JoinSync(SyncCode.Generate())), primary: true);
        start.HorizontalAlignment = HorizontalAlignment.Left;
        groups.Add(Group(t("devices.off.title"), UI.V(12, Wrap(UI.Text(t("devices.off.detail"), 11.5, Theme.TextSecondary)), start),
            Row(t("devices.join.title"), t("devices.join.detail"), Controls.Push(t("devices.join"), () => EnterCode(t("devices.join.title"), t("devices.join.detail"), false)))));
    }

    void Running(List<UIElement?> groups)
    {
        var sync = state.Sync;
        var code = sync.Code?.Display ?? "—";
        var address = sync.Port is { } port && LocalAddress() is { } host ? $"{host}:{port}" : "—";
        groups.Add(Group(t("devices.this"),
            Row(t("devices.code"), t("devices.codeDetail"), UI.H(8, UI.Text(code, 13, Theme.TextPrimary, FontWeights.SemiBold, mono: true), Copy(code, t("devices.copy")),
                Controls.Push(t("devices.change"), () => EnterCode(t("devices.changeTitle"), t("devices.changeDetail"), true)))),
            Row(t("devices.name"), "", UI.H(6, UI.Text(sync.DeviceName, 12, Theme.TextSecondary), UI.RoundButton(Icons.Edit, EnterName, t("devices.rename")))),
            Row(t("devices.address"), t("devices.addressDetail"), UI.H(6, UI.Text(address, 12, Theme.TextSecondary, mono: true), Copy(address, t("win.copyAddress"))))));
        var others = sync.Connected;
        groups.Add(Group(t("devices.others"), others.Count == 0 ? [Wrap(UI.Text(t("devices.none"), 11.5, Theme.TextSecondary))]
            : [.. others.Select(o => UI.Between(UI.Text(o.Name, 13, Theme.TextPrimary, FontWeights.Medium), UI.Text(t("devices.online"), 11, Theme.Emerald)))]));
        var leave = Controls.Push(t("devices.leave"), () => Sheets.Confirm(this, t("devices.leaveTitle"), t("devices.leaveDetail"), t("devices.leave"), () => Attempt(state.Sync.Leave)));
        leave.HorizontalAlignment = HorizontalAlignment.Left;
        groups.Add(leave);
    }

    static Button Copy(string text, string name) => UI.RoundButton(Icons.Copy, () => Clipboard.SetDataObject(text), name);

    void EnterCode(string title, string detail, bool changing) => EnterText(title, detail, t("devices.code"), "", "XXXX-XXXX-XXXX-XXXX", t("devices.join"), text =>
    {
        if (SyncCode.Parse(text) is not { } code) return Msg.Of("devices.codeInvalid");
        Attempt(() => state.JoinSync(code));
        return null;
    }, changing ? Controls.Push(t("devices.generate"), () => { CloseSheet(); Attempt(() => state.JoinSync(SyncCode.Generate())); }) : null);

    void EnterName() => EnterText(t("devices.name"), t("devices.nameDetail"), t("devices.name"), state.Sync.DeviceName, Environment.MachineName, t("common.save"), text =>
    {
        if (text.Trim() is { Length: > 0 } name && name != state.Sync.DeviceName) Attempt(() => state.Sync.Rename(name));
        return null;
    });

    /// 只填一项的弹框。`submit` 返回不能提交的原因。
    void EnterText(string title, string detail, string label, string value, string hint, string action, Func<string, Msg?> submit, UIElement? extra = null) => ShowSheet(() =>
    {
        var (view, box) = Controls.Text(label, value, hint);
        var problem = new Border();
        var ok = Controls.Push(action, () =>
        {
            if (submit(box.Text) is { } error) Scaled(() => problem.Child = Sheets.Problem(error.Text)); else CloseSheet();
        }, primary: true);
        ok.IsDefault = true;
        return UI.V(14, Sheets.Wrap(title, 15, Theme.TextPrimary, FontWeights.Bold), Sheets.Wrap(detail, 12, Theme.TextSecondary), view, problem,
            UI.Between(extra ?? new Border(), UI.H(8, Controls.Push(t("common.cancel"), CloseSheet), ok)));
    }, 400);

    async void Attempt(Func<Task> action)
    {
        (syncError, syncBusy) = (null, true);
        Render();
        try { await action(); }
        catch (Exception e) when (e is MsgException or SocketException or Win32Exception or Microsoft.Data.Sqlite.SqliteException or IOException or UnauthorizedAccessException) { syncError = Msg.From(e); }
        syncBusy = false;
        Render();
    }

    /// 本机在局域网里的地址，手动连接时给另一台用。只看有网关的有线和无线网卡：VPN、虚拟机网卡的地址别的机器连不上。
    static string? LocalAddress() => NetworkInterface.GetAllNetworkInterfaces()
        .Where(n => n.OperationalStatus == OperationalStatus.Up && n.NetworkInterfaceType is NetworkInterfaceType.Ethernet or NetworkInterfaceType.GigabitEthernet or NetworkInterfaceType.Wireless80211)
        .Select(n => n.GetIPProperties()).Where(p => p.GatewayAddresses.Any(g => g.Address.AddressFamily == AddressFamily.InterNetwork))
        .SelectMany(p => p.UnicastAddresses).FirstOrDefault(a => a.Address.AddressFamily == AddressFamily.InterNetwork)?.Address.ToString();
}
