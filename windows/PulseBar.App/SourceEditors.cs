using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using static PulseBar.I18n;

namespace PulseBar;

/// 配置窗口里的弹框。
static class Sheets
{
    public static TextBlock Wrap(string text, double size, Color color, FontWeight? weight = null) { var x = UI.Text(text, size, color, weight); x.TextWrapping = TextWrapping.Wrap; return x; }
    public static FrameworkElement Field(string title, params UIElement?[] items) => UI.V(5, [UI.Text(title, 12, Theme.TextPrimary, FontWeights.Medium), .. items]);
    public static TextBlock Hint(string text) => Wrap(text, 10.5, Theme.TextMuted);
    public static Border Problem(string text) => UI.Box(Wrap(text, 11, Theme.TextPrimary), Theme.Fade(Theme.Amber, 0.12), new(10, 7, 10, 8), 8, Theme.Fade(Theme.Amber, 0.35));

    /// 标题和按钮固定，中间的内容放不下时滚动，高度跟着窗口变。
    public static Grid Form(SettingsWindow window, FrameworkElement head, UIElement?[] fields, FrameworkElement? problem, FrameworkElement buttons)
    {
        var body = UI.V(16, fields);
        body.Margin = new(0, 0, 12, 2);
        var scroll = UI.Scroll(body);
        scroll.Margin = new(0, 16, -12, 0); // 滚动条放在弹框的右边距里
        scroll.Loaded += (_, _) => scroll.ScrollToVerticalOffset(window.SheetScroll);
        scroll.ScrollChanged += (_, e) => { if (e.VerticalChange != 0) window.SheetScroll = e.VerticalOffset; };
        var form = new Grid();
        foreach (var part in new[] { head, scroll, problem, buttons }.OfType<FrameworkElement>())
        {
            if (part == problem || part == buttons) part.Margin = new(0, 16, 0, 0);
            Grid.SetRow(part, form.RowDefinitions.Count);
            form.RowDefinitions.Add(new() { Height = part == scroll ? new(1, GridUnitType.Star) : GridLength.Auto });
            form.Children.Add(part);
        }
        return form;
    }

    public static void Confirm(SettingsWindow window, string title, string detail, string action, Action run) => window.ShowSheet(() =>
    {
        var ok = Controls.Push(action, () => { window.CloseSheet(); run(); }, primary: true);
        ok.IsDefault = true;
        var buttons = UI.H(8, Controls.Push(t("common.cancel"), window.CloseSheet), ok);
        buttons.HorizontalAlignment = HorizontalAlignment.Right;
        return UI.V(14, Wrap(title, 15, Theme.TextPrimary, FontWeights.Bold), Wrap(detail, 12, Theme.TextSecondary), buttons);
    }, 400);
}

/// 添加或编辑一个额度来源。
/// 读本机登录的：先列出会读什么，用户点“允许并添加”才第一次读取。填 key 的：点“验证并添加”试拉一次。
/// 验证失败可以重试、仍然添加或取消；编辑时直接保存，由刷新显示结果。
sealed class QuotaEditor
{
    readonly SettingsWindow window;
    readonly AppState state;
    readonly ProviderInfo info;
    readonly QuotaSource? existing;
    readonly string id;
    string? region, root;
    bool resets, testing, showsDetails, showsAdvanced;
    /// 手动勾过关联（包括以前）：换目录不再改动它，保存的就是界面上勾的。没勾过就不存，以后新加的用量来源也按默认关联。
    bool pickedLinks;
    int? minutes;
    List<string> links;
    Msg? failure;
    (FrameworkElement View, TextBox Box) name, tool;
    (FrameworkElement View, PasswordBox Box) key;

    QuotaEditor(SettingsWindow window, AppState state, ProviderInfo info, QuotaSource? existing)
    {
        (this.window, this.state, this.info, this.existing) = (window, state, info, existing);
        id = existing?.Id ?? Guid.NewGuid().ToString();
        region = existing?.Region ?? info.Regions.FirstOrDefault()?.Id;
        (resets, minutes) = (existing?.ReadResets ?? true, existing is null ? info.SuggestedMinutes : existing.RefreshMinutes);
        if (info.HasRoot)
        {
            // 默认选还没添加过、又确实有登录文件的目录。
            var used = state.Added.Where(e => e.Source.Provider == info.Id).Select(e => e.Source.Directory).ToHashSet(StringComparer.OrdinalIgnoreCase);
            var free = state.Roots(info.Id).Where(r => !used.Contains(r)).ToList();
            root = existing?.Directory ?? free.FirstOrDefault(HasLogin) ?? free.FirstOrDefault() ?? ProviderInfo.DefaultRoot(info.Id);
        }
        pickedLinks = existing?.UsageSources is not null;
        links = existing is null ? DefaultLinks() : [.. state.Links().GetValueOrDefault(id) ?? []];
    }

    public static void Open(SettingsWindow window, AppState state, ProviderInfo info, QuotaSource? existing)
    {
        var editor = new QuotaEditor(window, state, info, existing);
        window.ShowSheet(() =>
        {
            editor.name = Controls.Text(t("quotaSources.editor.name"), existing?.Nickname ?? "", info.Name);
            editor.tool = Controls.Text(t("quotaSources.editor.cliPath"), existing?.ToolPath ?? "", info.Tools.FirstOrDefault() ?? "");
            editor.key = Controls.Secret(info.Key?.Label.Text ?? "", existing is null ? info.Key?.Placeholder ?? "" : t("quotaSources.editor.keyUnchanged"));
            editor.key.Box.PasswordChanged += (_, _) => editor.UpdateButtons();
            return editor.Build();
        }, 500, editor);
        if (info.Key is not null) editor.key.Box.Focus();
    }

    /// 只看文件在不在，不读内容。WSL 目录不去碰：访问没运行的发行版会把它启动。
    bool HasLogin(string root) => Wsl.DistroOf(root) is null && File.Exists(Path.Combine(root, info.Id == "claude" ? ".credentials.json" : "auth.json"));

    /// 为空表示默认目录。
    string? CustomRoot => root is null || string.Equals(root, ProviderInfo.DefaultRoot(info.Id), StringComparison.OrdinalIgnoreCase) ? null : root;

    QuotaSource Make() => new()
    {
        Id = id, Provider = info.Id, Nickname = name.Box?.Text.Trim() is { Length: > 0 } n ? n : null, Region = info.Regions.Length == 0 ? null : region,
        Root = CustomRoot,
        ReadResets = resets, ToolPath = tool.Box?.Text.Trim() is { Length: > 0 } p ? p : null, RefreshMinutes = minutes,
        UsageSources = pickedLinks ? [.. links] : null,
        // 换了目录就是同意读另一个地方，重新记时间。
        ConsentedAt = info.Key is not null ? null : (existing?.Root == CustomRoot ? existing?.ConsentedAt : null) ?? DateTimeOffset.Now,
    };

    /// 现在保存会得到的默认值，不和别的订阅重复。
    List<string> DefaultLinks() => [.. state.Links(Make() with { UsageSources = null }).GetValueOrDefault(id) ?? []];

    void Refresh() => window.UpdateSheet(Build);
    void Change(Action change) { change(); Refresh(); }

    Button? primary;
    void UpdateButtons() { if (primary is not null) primary.IsEnabled = !testing && (info.Key is null || existing is not null || key.Box.Password.Trim().Length > 0); }

    FrameworkElement Build()
    {
        var head = UI.Lead(10, UI.Badge(info.Brand, 34), UI.V(2, UI.Text(t(existing is null ? "quotaSources.editor.addTitle" : "quotaSources.editor.editTitle", ("provider", info.Name)), 15, Theme.TextPrimary, FontWeights.Bold), Sheets.Wrap(info.Summary, 11, Theme.TextSecondary)));
        List<UIElement?> parts = [];
        if (info.HasRoot) parts.Add(Location());
        parts.Add(info.Key is { } k ? KeyFields(k) : Consent());
        parts.Add(Sheets.Field(t("quotaSources.editor.name"), Detach(name.View), Sheets.Hint(t("quotaSources.editor.nameHint"))));
        parts.Add(AdvancedSection());

        if (testing) foreach (var part in parts.OfType<UIElement>()) (part.IsEnabled, part.Opacity) = (false, 0.5); // 正在验证的就是这一组，等结果时不能改

        primary = Controls.Push(existing is not null ? t("common.save") : failure is not null ? t("quotaSources.editor.retry") : t(info.Key is null ? "quotaSources.editor.allowAndAdd" : "quotaSources.editor.verifyAndAdd"), Submit, primary: true);
        primary.IsDefault = true;
        UpdateButtons();
        var right = UI.H(8, testing ? UI.Text(t("win.testing"), 11, Theme.TextMuted) : null,
            failure is not null && existing is null && !testing ? Controls.Push(t(info.Key is null ? "quotaSources.editor.addAnyway" : "quotaSources.editor.saveAnyway"), () => Commit(Make(), Secret, null)) : null, primary);
        return Sheets.Form(window, head, [.. parts], failure is { } f && !testing ? Sheets.Problem(existing is null ? t("quotaSources.editor.testFailed", ("reason", f)) : f.Text) : null, UI.Between(Controls.Push(t("common.cancel"), window.CloseSheet), right));
    }

    /// 输入框在重搭时留用，先从旧的位置取下来。
    static FrameworkElement Detach(FrameworkElement view)
    {
        if (view.Parent is Panel p) p.Children.Remove(view);
        view.Margin = new();
        return view;
    }

    FrameworkElement Location()
    {
        var roots = state.Roots(info.Id);
        if (!roots.Contains(root!, StringComparer.OrdinalIgnoreCase)) roots.Add(root!);
        List<UIElement?> rows = [.. roots.Select(r => Controls.Choice(UI.Text(r, 11.5, Theme.TextPrimary, mono: true), string.Equals(r, root, StringComparison.OrdinalIgnoreCase), true, () => Pick(r), r))];
        var other = Controls.Push(t("quotaSources.editor.otherRoot"), () => { if (window.ChooseDirectory(root!) is { } chosen) Pick(chosen); });
        other.HorizontalAlignment = HorizontalAlignment.Left;
        return Sheets.Field(t("quotaSources.editor.root"), [.. rows, other]);
        void Pick(string r)
        {
            if (string.Equals(r, root, StringComparison.OrdinalIgnoreCase)) return;
            Change(() =>
            {
                (root, failure) = (r, null);
                if (!pickedLinks) links = DefaultLinks();
            });
        }
    }

    FrameworkElement Consent()
    {
        var disclosures = info.Disclosures(root ?? "");
        List<UIElement?> rows =
        [
            UI.Text(t(existing is null ? "quotaSources.editor.willDo" : "quotaSources.editor.does"), 12, Theme.TextPrimary, FontWeights.SemiBold),
            Sheets.Wrap(t("quotaSources.editor.consentSummary"), 11.5, Theme.TextSecondary),
        ];
        if (disclosures.Length > 0)
        {
            var toggle = UI.Button(UI.H(5, UI.Text(t("quotaSources.editor.readDetails"), 11, Theme.Cyan, FontWeights.Medium),
                UI.Icon(showsDetails ? Icons.Down : Icons.Right, 9, Theme.Cyan)), () => Change(() => showsDetails = !showsDetails), t("quotaSources.editor.readDetails"));
            toggle.HorizontalAlignment = HorizontalAlignment.Left;
            rows.Add(toggle);
            if (showsDetails)
            {
                foreach (var d in disclosures)
                {
                    var (glyph, color) = d.Kind switch { DisclosureKind.Key => (Icons.Key, Theme.Orange), DisclosureKind.Network => (Icons.Globe, Theme.Cyan), DisclosureKind.Command => (Icons.Command, Theme.Emerald), DisclosureKind.Database => (Icons.Database, Theme.Emerald), _ => (Icons.File, Theme.Emerald) };
                    var icon = UI.Icon(glyph, 12, color);
                    icon.HorizontalAlignment = HorizontalAlignment.Center;
                    var box = UI.Box(icon, Theme.Fade(color, 0.15), new(0), 7);
                    (box.Width, box.Height, box.VerticalAlignment, box.Margin) = (26, 26, VerticalAlignment.Top, new(0, 0, 10, 0));
                    DockPanel.SetDock(box, Dock.Left);
                    rows.Add(new DockPanel { Children = { box, UI.V(2, Sheets.Wrap(d.Title.Text, 11.5, Theme.TextPrimary, FontWeights.Medium), Sheets.Hint(d.Detail.Text)) } });
                }
            }
        }
        if (existing?.ConsentedAt is { } at) rows.Add(Sheets.Hint(t("quotaSources.editor.consentedAt", ("date", at.Wall().ToString("g", I18n.Culture)))));
        return UI.Box(UI.V(10, [.. rows]), Theme.Ink(0.04), new(12), 10, Theme.Ink(0.08));
    }

    FrameworkElement AdvancedSection()
    {
        var toggle = UI.Button(UI.H(5, UI.Text(t("quotaSources.editor.advanced"), 12, Theme.TextSecondary, FontWeights.Medium),
            UI.Icon(showsAdvanced ? Icons.Down : Icons.Right, 9.5, Theme.TextSecondary)), () => Change(() => showsAdvanced = !showsAdvanced), t("quotaSources.editor.advanced"));
        toggle.HorizontalAlignment = HorizontalAlignment.Left;
        if (!showsAdvanced) return toggle;
        List<UIElement?> items = [];
        if (info.Id == "claude")
            items.Add(UI.Between(UI.V(2, UI.Text(t("provider.claude.resetOption.title"), 12, Theme.TextPrimary, FontWeights.Medium), Sheets.Hint(t("provider.claude.resetOption.detail"))), UI.Switch(t("provider.claude.resetOption.title"), resets, () => Change(() => resets = !resets)), 14));
        if (info.Tools.Length > 0) items.Add(Sheets.Field(t("quotaSources.editor.cliPath"), Detach(tool.View), Sheets.Hint(t("quotaSources.editor.cliPathHint", ("paths", string.Join(t("common.listSeparator"), [.. info.Tools, "PATH"]))))));
        if (UsageLink.Supported(info.Id)) items.Add(UsageLinks());
        items.Add(Sheets.Field(t("settings.refresh.interval"), Controls.Minutes(minutes, m => Change(() => minutes = m), t("settings.refresh.interval"), t("quotaSources.editor.defaultInterval", ("count", state.RefreshMinutes)))));
        return UI.V(10, toggle, UI.Box(UI.V(14, [.. items]), Theme.Ink(0.03), new(12), 10, Theme.Ink(0.07)));
    }

    FrameworkElement KeyFields((Msg Label, string Placeholder, string Help) k)
    {
        List<UIElement?> parts = [];
        if (info.Regions.Length > 0)
            parts.Add(Sheets.Field(t("quotaSources.editor.region"), [.. info.Regions.Select(r => Controls.Choice(UI.Text(r.Name.Text, 12, Theme.TextPrimary), r.Id == region, true, () => Change(() => region = r.Id), r.Name.Text)), Sheets.Hint(t("quotaSources.editor.regionHint"))]));
        var host = info.ApiHost ?? info.Regions.First(r => r.Id == region).Host;
        var help = UI.Button(UI.Text(t("quotaSources.editor.getKey"), 10.5, Theme.Cyan), () => Process.Start(new ProcessStartInfo(k.Help) { UseShellExecute = true })?.Dispose(), k.Help);
        parts.Add(Sheets.Field(k.Label.Text, Detach(key.View), UI.Between(Sheets.Hint(t("quotaSources.editor.keyStorage", ("host", host))), help), info.KeyNote is { } note ? Sheets.Hint(note.Text) : null));
        return UI.V(14, [.. parts]);
    }

    FrameworkElement UsageLinks()
    {
        var all = state.Links();
        List<UIElement?> rows = [];
        foreach (var u in UsageLink.Linkable(info.Id, state.AllUsage()))
        {
            // 同一系列里已经关联了它的另一个订阅。默认关联的可以改选过来，选过的要先在那边取消。
            var owner = state.Added.FirstOrDefault(e => e.Source.Id != id && UsageLink.Family(e.Source.Provider) == UsageLink.Family(info.Id) && all.GetValueOrDefault(e.Source.Id)?.Contains(u.Id) == true);
            // OpenCode 分得出渠道：同一系列的两家都没选过时，可以都默认关联它。
            if (!pickedLinks && u.Kind == LogKind.OpenCode && owner is { Source.UsageSources: null } && owner.Source.Provider != info.Id) owner = null;
            var note = owner is not null ? t("quotaSources.editor.usageTaken", ("source", state.TitleOf(owner))) : !state.IsOn(u) ? t("quotaSources.editor.usageDisabled") : null;
            var row = Controls.Choice(UI.H(6, UI.Badge(u.BrandId, 16), UI.Text(u.Name, 11.5, Theme.TextPrimary), note is null ? null : UI.Text(note, 10, Theme.TextMuted)), links.Contains(u.Id), false,
                () => Change(() => { pickedLinks = true; if (!links.Remove(u.Id)) links.Add(u.Id); }), u.Name);
            if (owner?.Source.UsageSources is not null) (row.IsEnabled, row.Opacity) = (false, 0.5);
            rows.Add(row);
        }
        return Sheets.Field(t("quotaSources.editor.usage"), [.. rows, Sheets.Hint(t("quotaSources.editor.usageHint", ("provider", info.Name)))]);
    }

    string? Secret => info.Key is not null && key.Box.Password.Trim() is { Length: > 0 } s ? s : null;

    async void Submit()
    {
        if (existing is not null) { Commit(Make(), Secret, null); return; }
        Change(() => (testing, failure) = (true, null));
        window.Focus(); // 原来的焦点在锁住的表单里，不移走就收不到 Esc
        var (source, secret) = (Make(), Secret);
        try
        {
            var snapshot = await state.Test(source, secret);
            if (window.Showing(this)) Commit(source, secret, snapshot);
        }
        catch (ProviderException e) { if (window.Showing(this)) Change(() => (testing, failure) = (false, e.Msg)); }
    }

    void Commit(QuotaSource source, string? secret, ProviderSnapshot? snapshot)
    {
        try
        {
            if (existing is null) state.Add(source, secret, snapshot); else state.Edit(source, secret);
            window.CloseSheet();
            if (existing is null) window.Go(SettingsTarget.Of(SettingsPane.Subscriptions)); // 添加好了，回到列表
        }
        catch (MsgException e) { Change(() => (testing, failure) = (false, Msg.Of("quotaSources.editor.saveFailed", ("reason", e.Msg)))); }
    }
}

/// 添加或编辑一个 Claude Code 数据目录。
static class UsageEditor
{
    public static void Open(SettingsWindow window, AppState state, UsageSource? existing)
    {
        (FrameworkElement View, TextBox Box) path = default!, name = default!;
        var brand = existing?.BrandId ?? "claude";
        Msg? failure = null;
        window.ShowSheet(() =>
        {
            path = Controls.Text(t("usageSources.editor.directory"), "", t("usageSources.editor.directoryExample"));
            name = Controls.Text(t("usageSources.editor.name"), existing?.Name ?? "", t("usageSources.editor.defaultName"));
            return Build();
        }, 460);
        (existing is null ? path.Box! : name.Box!).Focus();

        FrameworkElement Build()
        {
            static FrameworkElement Detach(FrameworkElement view) { if (view.Parent is Panel p) p.Children.Remove(view); view.Margin = new(); return view; }
            FrameworkElement directory;
            if (existing is null)
            {
                var choose = Controls.Push(t("usageSources.editor.choose"), () => { if (window.ChooseDirectory(path.Box.Text) is { } chosen) path.Box.Text = chosen; });
                choose.Margin = new(8, 0, 0, 0);
                DockPanel.SetDock(choose, Dock.Right);
                directory = Sheets.Field(t("usageSources.editor.directory"), new DockPanel { Children = { choose, Detach(path.View) } }, Sheets.Hint(t("usageSources.editor.directoryHint")));
            }
            else directory = Sheets.Field(t("usageSources.editor.directory"), Sheets.Wrap(existing.Root, 11.5, Theme.TextPrimary), Sheets.Hint(t("usageSources.editor.directoryFixed")));
            var icons = new WrapPanel { Margin = new(0, 0, -6, -6) };
            foreach (var b in Theme.Brands)
            {
                var box = new Border { Child = UI.Badge(b, 30), Padding = new(3), CornerRadius = new(11), BorderThickness = new(1.5), BorderBrush = (b == brand ? Theme.Cyan : Colors.Transparent).Brush() };
                var button = UI.Button(box, () => { brand = b; window.UpdateSheet(Build); }, b);
                button.Margin = new(0, 0, 6, 6);
                icons.Children.Add(button);
            }
            var save = Controls.Push(t(existing is null ? "common.add" : "common.save"), Save, primary: true);
            save.IsDefault = true;
            var buttons = UI.H(8, Controls.Push(t("common.cancel"), window.CloseSheet), save);
            buttons.HorizontalAlignment = HorizontalAlignment.Right;
            return Sheets.Form(window, UI.Text(t(existing is null ? "usageSources.addFolder" : "usageSources.editor.editTitle"), 15, Theme.TextPrimary, FontWeights.Bold),
                [directory, Sheets.Field(t("usageSources.editor.name"), Detach(name.View)), Sheets.Field(t("usageSources.editor.icon"), icons)], failure is { } f ? Sheets.Problem(f.Text) : null, buttons);
        }

        void Save()
        {
            if (existing is not null) state.EditUsage(existing, name.Box.Text, brand);
            else if ((failure = state.AddUsage(path.Box.Text, name.Box.Text, brand)) is not null) { window.UpdateSheet(Build); return; }
            window.CloseSheet();
        }
    }
}
