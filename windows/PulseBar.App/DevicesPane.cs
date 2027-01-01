using System.ComponentModel;
using System.IO;
using System.Net.Sockets;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// 设置 → 设备：开关同步、同步码、其他电脑。
sealed partial class SettingsWindow
{
    Msg? syncError;
    bool syncBusy;
    bool showsTroubleshoot;
    /// 因为内容异常没有同步的请求数。
    int skipped;

    Page DevicesPane()
    {
        var sync = state.Sync;
        List<UIElement?> groups = [];
        if ((syncError ?? sync.Problem) is { } problem) groups.Add(Warning(problem.Text));
        if (state.IsSyncing) Running(groups); else Off(groups);
        foreach (var group in groups.OfType<UIElement>()) group.IsEnabled = !syncBusy;
        return new(TitleOf(SettingsPane.Devices), t("devices.subtitle"), groups);
    }

    void Off(List<UIElement?> groups)
    {
        var start = Controls.Push(t("devices.start"), () => Attempt(() => state.JoinSync(SyncCode.Generate())), primary: true);
        start.HorizontalAlignment = HorizontalAlignment.Left;
        groups.Add(Group(t("devices.off.title"), UI.V(12, Wrap(UI.Text(t("devices.off.detail"), 11.5, Theme.TextSecondary)), start),
            Row(t("devices.join.title"), t("devices.join.detail"), Controls.Push(t("devices.join"), () => EnterCode(t("devices.join.title"), t("devices.join.detail"), false)))));
        groups.Add(Group(t("devices.this"), NameRow()));
    }

    /// 失焦或按回车自动保存本机名称；不开同步时允许留空（status.json 省略 alias）。
    FrameworkElement NameRow()
    {
        var (view, box) = Controls.Text(t("devices.name"), state.Sync.DeviceName, t("devices.name"));
        deviceNameBox = box;
        view.Width = 200;
        void Commit()
        {
            if (rebuilding || box != deviceNameBox || !box.IsLoaded) return;
            var trimmed = box.Text.Trim();
            if (trimmed.Length == 0 && state.Sync.IsOn) { box.Text = state.Sync.DeviceName; return; }
            if (trimmed != box.Text) box.Text = trimmed;
            if (trimmed != state.Sync.DeviceName) CommitDeviceName(trimmed);
        }
        box.LostKeyboardFocus += (_, _) =>
        {
            Commit();
            if (pendingRender) DeferRender();
        };
        box.KeyDown += (_, e) =>
        {
            if (e.Key != Key.Enter) return;
            e.Handled = true;
            Commit();
            Keyboard.ClearFocus();
            if (pendingRender) DeferRender();
        };
        return Row(t("devices.name"), t("devices.nameDetail"), view);
    }

    async void CommitDeviceName(string trimmed)
    {
        try { await state.Sync.Rename(trimmed); }
        catch (Exception e) when (e is MsgException or SocketException or Win32Exception or Microsoft.Data.Sqlite.SqliteException or IOException or UnauthorizedAccessException)
        {
            syncError = Msg.From(e);
            DeferRender();
        }
    }

    void Running(List<UIElement?> groups)
    {
        var sync = state.Sync;
        var code = sync.Code?.Display ?? "—";
        if (state.Firewall != FirewallState.Open) groups.Add(Group(t("win.firewall.title"), state.Firewall == FirewallState.Managed ? Warning(t("win.firewall.managed"))
            : UI.Between(Warning(t("win.firewall.detail")), Controls.Push(t("win.firewall.allow"), () => Attempt(state.AllowThroughFirewall), primary: true), 16)));
        var address = sync.Port is { } port && LocalAddress() is { } host ? $"{host}:{port}" : "—";
        groups.Add(Group(t("devices.this"),
            Row(t("devices.code"), t("devices.codeDetail"), UI.H(8, UI.Text(code, 13, Theme.TextPrimary, FontWeights.SemiBold, mono: true), Copy(code, t("devices.copy")),
                Controls.Push(t("devices.change"), () => EnterCode(t("devices.changeTitle"), t("devices.changeDetail"), true)))),
            NameRow()));
        var (devices, links, addresses) = (state.Devices, state.DeviceLinks, sync.Addresses);
        List<FrameworkElement> others = [.. devices.Select(d => DeviceRow(d, links.TryGetValue(d.Id, out var link) ? link : null)),
            .. links.Where(l => devices.All(d => d.Id != l.Key)).OrderBy(l => l.Key, StringComparer.Ordinal).Select(l => Pending(t("devices.nearby"), l.Value)),
            .. addresses.OrderBy(a => a.Key, StringComparer.Ordinal).Select(a => UI.Between(Pending(a.Key, a.Value), UI.RoundButton(Icons.Close, () => sync.Forget(a.Key), t("common.remove"))))];
        if (others.Count == 0) others.Add(Wrap(UI.Text(t("devices.none"), 11.5, Theme.TextSecondary)));
        groups.Add(Group(t("devices.others"), [.. others]));
        groups.Add(Group(null,
            UI.Button(Row(t("devices.cantFind"), t("devices.cantFindDetail"), UI.Icon(showsTroubleshoot ? Icons.Up : Icons.Down, 10, Theme.TextSecondary)),
                () => { showsTroubleshoot = !showsTroubleshoot; Render(); }, t("devices.cantFind"), slow: true),
            showsTroubleshoot ? Row(t("devices.address"), t("devices.addressDetail"), UI.H(6, UI.Text(address, 12, Theme.TextSecondary, mono: true), Copy(address, t("win.copyAddress")))) : null,
            showsTroubleshoot ? Row(t("devices.manual"), t("devices.manualDetail"), Controls.Push(t("devices.connect"), EnterAddress)) : null));
        if (sync.Removed.Count > 0)
            groups.Add(Group(t("devices.removed"), [.. sync.Removed.OrderBy(r => r.Key, StringComparer.Ordinal).Select(r => UI.Between(UI.Text(r.Value, 13, Theme.TextPrimary), Controls.Push(t("devices.restore"), () => Attempt(() => sync.Restore(r.Key)))))]));
        if (skipped > 0) groups.Add(Warning(t("devices.skipped", ("count", skipped))));
        var leave = Controls.Push(t("devices.leave"), () => Sheets.Confirm(this, t("devices.leaveTitle"), t("devices.leaveDetail"), t("devices.leave"), () => Attempt(state.LeaveSync)));
        leave.HorizontalAlignment = HorizontalAlignment.Left;
        groups.Add(leave);
    }

    FrameworkElement DeviceRow(SyncDevice d, SyncLink? link)
    {
        var state = link switch { null => t("devices.offline"), { State: SyncLinkState.Online } => t("devices.online"), { Problem: { } problem } => problem.Text, _ => t("devices.connecting") };
        var clock = Math.Abs(d.ClockOffset) > 300 ? Warning(t("devices.clock", ("count", Math.Round(Math.Abs(d.ClockOffset) / 60)))) : null;
        return UI.Between(Titled(Origin.Icon(d.Os), link?.State == SyncLinkState.Online ? Theme.Emerald : Theme.TextMuted, UI.Text(d.Title, 13, Theme.TextPrimary, FontWeights.Medium),
                Wrap(UI.Text($"{state} · {UI.Ago(d.SyncedAt, DateTimeOffset.Now)}", 11, Theme.TextSecondary)), clock),
            More((t("devices.rename"), () => EnterAlias(d)),
                (t("common.remove"), () => Sheets.Confirm(this, t("devices.removeTitle", ("device", d.Title)), t("devices.removeDetail"), t("common.remove"), () => Attempt(() => this.state.RemoveDevice(d))))), 12);
    }

    /// 还不知道是哪台的：刚发现的，或者手动输入的地址。
    static FrameworkElement Pending(string title, SyncLink link) => Titled(Icons.Antenna, Theme.TextMuted, UI.Text(title, 13, Theme.TextPrimary),
        link.Problem is { } problem ? Warning(problem.Text) : UI.Text(t("devices.connecting"), 11, Theme.TextSecondary));

    static DockPanel Titled(string icon, Color color, params UIElement?[] lines)
    {
        var mark = UI.Icon(icon, 17, color);
        (mark.Width, mark.HorizontalAlignment) = (28, HorizontalAlignment.Left);
        return UI.Lead(4, mark, UI.V(2, lines));
    }

    async Task CountSkipped()
    {
        var count = state.Sync.IsOn ? await state.UnsyncableRequests() : 0;
        if (count == skipped) return;
        skipped = count;
        if (pane == SettingsPane.Devices) RequestRender();
    }

    static Button Copy(string text, string name) => UI.RoundButton(Icons.Copy, () => Clipboard.SetDataObject(text), name);

    void EnterCode(string title, string detail, bool changing) => EnterText(title, detail, t("devices.code"), "", "XXXX-XXXX-XXXX-XXXX", t("devices.join"), text =>
    {
        if (SyncCode.Parse(text) is not { } code) return Msg.Of("devices.codeInvalid");
        Attempt(() => state.JoinSync(code));
        return null;
    }, changing ? Controls.Push(t("devices.generate"), () => { CloseSheet(); Attempt(() => state.JoinSync(SyncCode.Generate())); }) : null);

    /// 只改这台上显示的名字；留空就用对方报的。
    void EnterAlias(SyncDevice d) => EnterText(t("devices.rename"), "", t("devices.name"), d.Alias ?? "", d.Name, t("common.save"), text => { Attempt(() => state.Sync.Rename(d.Id, text)); return null; });

    void EnterAddress() => EnterText(t("devices.manual"), t("devices.manualDetail"), t("devices.address"), "", "192.168.1.20:52000", t("devices.connect"), text => state.Sync.Connect(text) ? null : Msg.Of("devices.addressInvalid"));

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
        return UI.V(14, Sheets.Wrap(title, 15, Theme.TextPrimary, FontWeights.Bold), detail.Length == 0 ? null : Sheets.Wrap(detail, 12, Theme.TextSecondary), view, problem,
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
        await CountSkipped();
    }

    /// 本机在局域网里的地址，手动连接时给另一台用。
    static string? LocalAddress() => Firewall.LanAdapters().SelectMany(n => n.GetIPProperties().UnicastAddresses)
        .FirstOrDefault(a => a.Address.AddressFamily == AddressFamily.InterNetwork)?.Address.ToString();
}
