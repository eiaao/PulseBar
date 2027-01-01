using System.IO;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using static PulseBar.TestTools;

namespace PulseBar;

/// 真的配置窗口，放在屏幕外面，不抢焦点。
public sealed class SettingsWindowTests : ChineseTests
{
    /// WPF 要单独的 STA 线程和消息循环。
    internal static void OnWindowThread(Func<Task> body)
    {
        Exception? failure = null;
        var thread = new Thread(() =>
        {
            var dispatcher = Dispatcher.CurrentDispatcher;
            SynchronizationContext.SetSynchronizationContext(new DispatcherSynchronizationContext(dispatcher));
            dispatcher.InvokeAsync(async () => { try { await body(); } catch (Exception e) { failure = e; } dispatcher.InvokeShutdown(); });
            Dispatcher.Run();
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.Null(failure);
    }

    internal static IEnumerable<T> Find<T>(DependencyObject root) where T : DependencyObject
    {
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is T found) yield return found;
            foreach (var inner in Find<T>(child)) yield return inner;
        }
    }

    internal static Button Named(DependencyObject root, string name) => Find<Button>(root).First(b => System.Windows.Automation.AutomationProperties.GetName(b) == name);
    internal static void Click(Button button) => button.RaiseEvent(new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent));

    static AppState Open(string data)
    {
        File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(new Settings { Language = "zh-CN" }));
        return new(data);
    }

    internal static SettingsWindow Show(AppState state)
    {
        var window = new SettingsWindow(state) { WindowStartupLocation = WindowStartupLocation.Manual, Left = -20000, Top = 0, ShowActivated = false, ShowInTaskbar = false };
        window.Show();
        return window;
    }

    static void Escape(SettingsWindow window) => window.RaiseEvent(new KeyEventArgs(Keyboard.PrimaryDevice, PresentationSource.FromVisual(window)!, 0, Key.Escape) { RoutedEvent = Keyboard.PreviewKeyDownEvent });

    /// 行高不同时，越过一行的一半才换位；一次移动越过好几行也不能漏，到头为止。
    [Theory, InlineData(0, 25, 0), InlineData(0, 27, 1), InlineData(0, 91, 1), InlineData(0, 93, 2), InlineData(0, 999, 3), InlineData(3, -39, 3), InlineData(3, -41, 2), InlineData(3, -107, 1), InlineData(1, -27, 0), InlineData(2, 0, 2)]
    public void DraggedRowLandsPastTheMiddle(int from, double offset, int to) => Assert.Equal(to, SettingsWindow.Landing([52, 52, 80, 52], from, offset));

    /// 每个目的地落到对的页；添加页里 Esc 先清空，再回到列表。
    [Fact] public void DestinationsOpenTheRightPage() => OnWindowThread(async () =>
    {
        using var state = Open(Temp());
        var window = Show(state);
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        bool Shows(string key, params (string, object)[] args) { window.UpdateLayout(); return Find<TextBlock>(window).Any(x => x.Text == I18n.t(key, args)); }
        TextBox Search() => Find<TextBox>(window).Single();
        Assert.True(Shows("quotaSources.page.subtitle"));
        window.Go(SettingsTarget.AddSubscription);
        window.Go(SettingsTarget.LastPane);
        Assert.True(Shows("quotaSources.add.subtitle"));
        Search().Text = "nothing";
        Assert.True(Shows("quotaSources.noMatch", ("query", "nothing")));
        Escape(window);
        Assert.Equal("", Search().Text);
        Escape(window);
        Assert.True(Shows("quotaSources.page.subtitle"));
        window.Go(SettingsTarget.AddSubscription);
        Click(Named(window, I18n.t("settings.pane.subscriptions"))); // 在左侧点“订阅”也回到列表
        Assert.True(Shows("quotaSources.page.subtitle"));
        window.Go(SettingsTarget.EditSubscription("gone")); // 别的电脑上的来源
        Assert.True(Shows("quotaSources.page.subtitle"));
        foreach (var (pane, key) in new[] { (SettingsPane.LocalUsage, "usageSources.subtitle"), (SettingsPane.StatusBar, "settings.statusBar.subtitle"), (SettingsPane.Alerts, "settings.alerts.subtitle"), (SettingsPane.Advanced, "settings.statusFile.title"), (SettingsPane.About, "settings.about.project") })
        {
            window.Go(SettingsTarget.Of(pane));
            Assert.True(Shows(key), key);
        }
        Assert.Contains("`machine=` (`local`, paired machine ID, or `unknown` on legacy snapshots)", SettingsWindow.AgentGuide);
        Assert.Contains("credits_age=", SettingsWindow.AgentGuide);
        Assert.Contains("credits_machine=", SettingsWindow.AgentGuide);
        Assert.Contains("credits_machine_alias=", SettingsWindow.AgentGuide);
        Assert.Contains("`partial` or `partial=<reason>`", SettingsWindow.AgentGuide);
        window.Close();
    });

    /// 正在设备名输入框打字时，后台刷新不得重建输入框或保存半截名称；页面切换后旧框延迟失焦也必须忽略。
    [Fact] public void BackgroundRefreshDoesNotInterruptDeviceNameEditing() => OnWindowThread(async () =>
    {
        using var state = Open(Temp());
        var original = state.Sync.DeviceName;
        var window = Show(state);
        try
        {
            window.Go(SettingsTarget.Of(SettingsPane.Devices));
            window.UpdateLayout();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var box = Find<TextBox>(window).Single();
            Assert.True(box.IsLoaded);
            Keyboard.Focus(box);
            box.Text = "Half";
            state.Redraw();
            window.UpdateLayout();
            Assert.Same(box, Find<TextBox>(window).Single());
            Assert.Equal("Half", box.Text);
            Assert.Equal(original, state.Sync.DeviceName);

            // 切走页面后，旧 TextBox 延迟触发 LostKeyboardFocus 不得覆盖设备名。
            window.Go(SettingsTarget.Of(SettingsPane.General));
            window.UpdateLayout();
            box.RaiseEvent(new KeyboardFocusChangedEventArgs(Keyboard.PrimaryDevice, 0, box, window) { RoutedEvent = Keyboard.LostKeyboardFocusEvent });
            await Dispatcher.Yield(DispatcherPriority.Background);
            Assert.Equal(original, state.Sync.DeviceName);
        }
        finally { window.Close(); }
    });

    /// 改完设备名直接点击“开启同步”或侧边栏按钮时，失焦保存不得同步拆除当前视觉树导致首次点击失效。
    [Fact] public void DeviceNameBlurDoesNotTearDownClickedButton() => OnWindowThread(async () =>
    {
        using var state = Open(Temp());
        var window = Show(state);
        try
        {
            window.Go(SettingsTarget.Of(SettingsPane.Devices));
            window.UpdateLayout();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            var box = Find<TextBox>(window).Single();
            Assert.True(box.IsLoaded);
            var start = Named(window, I18n.t("devices.start"));
            var general = Named(window, I18n.t("settings.pane.general"));
            Keyboard.Focus(box);
            box.Text = "Renamed PC";

            // 模拟点击其他按钮时 MouseDown 先触发失焦。
            box.RaiseEvent(new KeyboardFocusChangedEventArgs(Keyboard.PrimaryDevice, 0, box, general) { RoutedEvent = Keyboard.LostKeyboardFocusEvent });
            Assert.Equal("Renamed PC", state.Sync.DeviceName);
            Assert.True(start.IsLoaded);
            Assert.True(general.IsLoaded);

            // 紧接着的首次 Click 立即生效。
            Click(general);
            window.UpdateLayout();
            await Dispatcher.Yield(DispatcherPriority.Background);
            Assert.Contains(Find<TextBlock>(window), x => x.Text == I18n.t("settings.general.subtitle"));
        }
        finally { window.Close(); }
    });

    /// 几个 Codex 订阅，默认目录是临时的空目录：没有登录文件，保存后的刷新不会联网。
    static void WithCodex(Func<string, QuotaSource[]> sources, Func<AppState, SettingsWindow, string, Task> body) => OnWindowThread(async () =>
    {
        var (data, home, before) = (Temp(), Temp(), Environment.GetEnvironmentVariable("CODEX_HOME"));
        Environment.SetEnvironmentVariable("CODEX_HOME", home);
        try
        {
            File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(new Settings { Language = "zh-CN", Quotas = [.. sources(home)] }));
            using var state = new AppState(data);
            var window = Show(state);
            await body(state, window, home);
            window.Close();
        }
        finally { Environment.SetEnvironmentVariable("CODEX_HOME", before); }
    });

    static void Edit(AppState state, SettingsWindow window, string id) { QuotaEditor.Open(window, state, state.Original(id)!.Info, state.Original(id)); window.UpdateLayout(); }
    static void Press(SettingsWindow window, string name) { Click(Named(window, name)); window.UpdateLayout(); }

    /// 同目录的两个 Codex，日志归先添加的 a。编辑 a 时要看得到，补选别的来源不能把它让给 b。
    [Fact] public void EditingShowsTheLinksInUse() => WithCodex(_ => [new() { Id = "a", Provider = "codex" }, new() { Id = "b", Provider = "codex" }], (state, window, _) =>
    {
        Edit(state, window, "a");
        Press(window, I18n.t("quotaSources.editor.advanced"));
        Assert.Equal("✓", System.Windows.Automation.AutomationProperties.GetItemStatus(Named(window, "Codex")));
        Press(window, "OpenCode");
        Press(window, I18n.t("common.save"));
        Assert.Equal(["codex", "opencode"], state.Links()["a"].Order());
        Assert.Empty(state.Links()["b"]);
        return Task.CompletedTask;
    });

    /// 换目录：从没勾过的按新目录重算，不存成手选，显示的就是保存后的；以前勾过的不动。
    [Theory, InlineData(false), InlineData(true)] public void MovingADirectoryKeepsPickedLinks(bool picked) => WithCodex(home =>
    [
        new() { Id = "a", Provider = "codex", Root = home + "-old", UsageSources = picked ? ["opencode"] : null }, new() { Id = "b", Provider = "codex" },
    ], (state, window, home) =>
    {
        Edit(state, window, "a");
        Press(window, I18n.t("quotaSources.editor.advanced"));
        Press(window, home);
        Assert.Equal(picked ? "" : "✓", System.Windows.Automation.AutomationProperties.GetItemStatus(Named(window, "Codex")));
        Press(window, I18n.t("common.save"));
        Assert.Equal(picked ? ["opencode"] : null, state.Original("a")!.UsageSources);
        Assert.Equal([picked ? "opencode" : "codex"], state.Links()["a"]);
        Assert.Equal(picked ? ["codex"] : [], state.Links()["b"]);
        return Task.CompletedTask;
    });

    /// 别的订阅默认占着的可以改选过来，手选的才不能动；花自己额度的工具不列出来。
    [Fact] public void DefaultLinksCanBeTakenOver() => WithCodex(_ => [new() { Id = "a", Provider = "glm" }, new() { Id = "b", Provider = "glm", UsageSources = ["opencode"] }, new() { Id = "c", Provider = "glm" }], (state, window, _) =>
    {
        Edit(state, window, "c");
        Press(window, I18n.t("quotaSources.editor.advanced"));
        Assert.False(Named(window, "OpenCode").IsEnabled);
        Assert.DoesNotContain(Find<Button>(window), b => System.Windows.Automation.AutomationProperties.GetName(b) is "Copilot CLI" or "Antigravity CLI");
        Press(window, "Codex");
        Press(window, I18n.t("common.save"));
        Assert.Equal(["codex"], state.Links()["c"]);
        Assert.DoesNotContain("codex", state.Links()["a"]);
        return Task.CompletedTask;
    });

    /// 最小窗口里，和先打开表单再缩小窗口时，按钮都要看得到；添加目录出错时也一样。
    [Theory, InlineData("zh-CN"), InlineData("de-DE")] public void ButtonsStayInTheSmallestWindow(string language) => OnWindowThread(async () =>
    {
        using var state = Open(Temp());
        I18n.Use(language);
        var window = Show(state);
        List<string> hidden = [];
        async Task Look(string what, params string[] names)
        {
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            window.UpdateLayout();
            var content = (FrameworkElement)window.Content;
            foreach (var name in names)
            {
                var button = Named(window, I18n.t(name));
                var bounds = button.TransformToAncestor(content).TransformBounds(new(button.RenderSize));
                if (bounds.Top < 0 || bounds.Bottom > content.ActualHeight) hidden.Add($"{what} {name} {bounds.Top:0}–{bounds.Bottom:0}，窗口高 {content.ActualHeight:0}");
            }
        }
        QuotaEditor.Open(window, state, ProviderInfo.All.First(p => p.Id == "codex"), null);
        await Look("默认大小", "common.cancel", "quotaSources.editor.allowAndAdd");
        (window.Width, window.Height) = (window.MinWidth, window.MinHeight);
        await Look("打开后缩小", "common.cancel", "quotaSources.editor.allowAndAdd");
        UsageEditor.Open(window, state, null);
        await Look("添加目录", "common.cancel", "common.add");
        Press(window, I18n.t("common.add"));
        await Look("添加目录出错", "common.cancel", "common.add");
        Assert.Equal([], hidden);
        window.Close();
    });

    /// 选了别的大小，高亮马上跟着变。
    [Fact] public void PanelSizeHighlightFollows() => OnWindowThread(() =>
    {
        using var state = Open(Temp());
        var window = Show(state);
        window.Go(SettingsTarget.Of(SettingsPane.General));
        window.UpdateLayout();
        Press(window, I18n.t("win.size.large"));
        Assert.Equal(PanelSize.Large, state.PanelSize);
        Assert.Equal(FontWeights.SemiBold, Find<TextBlock>(window).First(x => x.Text == I18n.t("win.size.large")).FontWeight);
        window.Close();
        return Task.CompletedTask;
    });

    /// 用等放行才回答的假 qodercli 验证。期间表单不能改；取消、按 Esc、关窗、从面板跳到别的页以后结果才回来，也不再添加。
    [Theory, InlineData("", 1), InlineData("cancel", 0), InlineData("esc", 0), InlineData("close", 0), InlineData("go", 0)] public void LeavingWhileVerifyingDiscardsTheResult(string leaving, int added) => OnWindowThread(async () =>
    {
        var (data, home) = (Temp(), Temp());
        var tool = Path.Combine(home, "qodercli.cmd");
        File.WriteAllText(tool, """
            @echo off
            cd /d "HOME"
            set /p line=
            echo {"response":{"request_id":"1"}}
            set /p line=
            echo.> asked
            :wait
            if not exist go (ping -n 1 127.0.0.1 >nul & goto wait)
            echo {"response":{"request_id":"2","response":{"usage":{"userQuota":{"total":100,"remaining":60}}}}}
            echo.> answered
            """.Replace("HOME", home).ReplaceLineEndings("\r\n"));
        async Task Until(Func<bool> done, string what) { for (var i = 0; i < 400 && !done(); i++) await Task.Delay(50); Assert.True(done(), what); }

        using var state = Open(data);
        var window = Show(state);
        QuotaEditor.Open(window, state, ProviderInfo.All.First(p => p.Id == "qoder"), null);
        window.UpdateLayout();
        Press(window, I18n.t("quotaSources.editor.advanced"));
        var boxes = Find<TextBox>(window).ToList();
        boxes.First(b => System.Windows.Automation.AutomationProperties.GetName(b) == I18n.t("quotaSources.editor.cliPath")).Text = tool;
        Click(Named(window, I18n.t("quotaSources.editor.allowAndAdd")));
        await Until(() => File.Exists(Path.Combine(home, "asked")), "没有开始验证");
        window.UpdateLayout();
        var locked = boxes.All(b => !b.IsEnabled);

        if (leaving == "cancel") Click(Named(window, I18n.t("common.cancel")));
        else if (leaving == "esc") Escape(window);
        else if (leaving == "close") window.Close();
        else if (leaving == "go") window.Go(SettingsTarget.Of(SettingsPane.LocalUsage));
        File.WriteAllText(Path.Combine(home, "go"), "");
        await Until(() => File.Exists(Path.Combine(home, "answered")), "没有回答");
        for (var i = 0; i < (added == 0 ? 20 : 200) && !state.Added.Any(); i++) await Task.Delay(50);
        Assert.Equal((added, true), (state.Added.Count(), locked));
        if (leaving == "go")
        {
            window.UpdateLayout();
            Assert.Contains(Find<TextBlock>(window), x => x.Text == I18n.t("usageSources.subtitle")); // 不跳回订阅页
            Assert.DoesNotContain(Find<Button>(window), b => System.Windows.Automation.AutomationProperties.GetName(b) == I18n.t("common.cancel"));
        }
        if (leaving != "close") window.Close();
        await HistoryWritten(state);
    });

    /// 总览写的“几项需处理”和点进去能处理的行一样多：合卡上别的电脑的错误在这台处理不了，本机没被选用的那个失败了也要算。
    /// 本机的 a 和“远”上的来源、本机的 b 是同一个账号，都比 a 新、剩 3%；current 是另一个账号。
    [Theory]
    [InlineData("只有远端失败", null, false, true, false)]
    [InlineData("远端和本机的另一张卡", "current", false, true, false)]
    [InlineData("本机选用的那个", "b", true, false, false)]
    [InlineData("远端也失败，选用本机的", "b", true, true, false)]
    [InlineData("本机失败，显示远端的", "a", false, false, true)]
    public void AttentionCountMatchesWhatCanBeHandledHere(string name, string? failing, bool hasB, bool remoteFails, bool remoteIsFine) => OnWindowThread(async () =>
    {
        var data = Temp();
        QuotaSource Codex(string id) => new() { Id = id, Provider = "codex", Root = Temp(), Nickname = $"<{id}>" };
        ProviderSnapshot Snap(double left, int age, string account) => new("P", DateTimeOffset.Now.AddSeconds(-age)) { Windows = [new("weekly", Msg.Of("window.weekly"), 100 - left, DateTimeOffset.Now.AddDays(2), 604_800)], AccountKey = account };
        var expired = Msg.Of("sync.failure.auth");
        List<QuotaEntry> locals = [new(Codex("a"), new() { Snapshot = Snap(30, 150, "x") }), new(Codex("current"), new() { Snapshot = Snap(30, 60, "z") })];
        if (hasB) locals.Add(new(Codex("b"), new() { Snapshot = Snap(3, 60, "x") }));
        if (locals.Find(e => e.Id == failing) is { } bad) (bad.State.Error, bad.State.Failure) = (expired, SyncFailure.Auth);
        SyncDevice far = new(new('c', 32), "远", null, "windows", "1", DateTimeOffset.Now, 0, null,
            new(null, !remoteFails && !remoteIsFine ? [] : [new("r", "codex", "", "x", null, [], remoteFails ? SyncFailure.Auth : null, SyncState.Snapshot.From(Snap(3, 75, "x")))], []));
        File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(new Settings { Language = "zh-CN", Quotas = [.. locals.Select(e => e.Source)] }));
        using var state = new AppState(data);
        // 只换数据，不开同步，也不刷新。
        void Put(string field, object value) => typeof(AppState).GetField(field, System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!.SetValue(state, value);
        Put("demoEntries", locals);
        Put("demoDevices", new List<SyncDevice> { far });

        SettingsTarget? target = null;
        PopoverView view = new(state) { FullHeight = true, SettingsRequested = t => target = t };
        void Open(string? detail) { view.Show(PopoverView.Page.Quotas, detail); view.Measure(new(view.Width, double.PositiveInfinity)); view.Arrange(new(view.DesiredSize)); view.UpdateLayout(); }
        List<Button> Handles(DependencyObject root) => [.. Find<Button>(root).Where(b => System.Windows.Automation.AutomationProperties.GetName(b) == I18n.t("quota.handleError"))];
        string[] Texts() => [.. Find<TextBlock>(view).Select(x => x.Text)];

        Open(null);
        var told = Texts().Where(x => x.EndsWith("项需处理")).ToArray();
        var entry = Handles(view).SingleOrDefault();
        if (entry is not null) Click(entry);

        var window = Show(state);
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        window.Go(target ?? SettingsTarget.Of(SettingsPane.Subscriptions));
        window.UpdateLayout();
        var rows = Find<UserControl>(window).Where(r => Handles(r).Count > 0).Select(r => System.Windows.Automation.AutomationProperties.GetName(r)).ToList();
        window.Close();
        Eq($"{name}：点进去能处理的", rows.Select(r => locals.Single(e => r.Contains(e.Source.Nickname!)).Id), failing is null ? [] : new[] { failing });
        Eq($"{name}：总览写的", told, failing is null ? [] : new[] { "1 项需处理" });
        Eq($"{name}：总览去哪里", target, failing is null ? null : SettingsTarget.Of(SettingsPane.Subscriptions));

        // 详情里照旧写明是谁的错误；是本机的才有“去处理”，并打开那一个。
        target = null;
        var card = state.Entries.Single(e => e.Id != "current");
        Open(card.Id);
        await HistoryWritten(state); // 详情在后台读历史库
        Eq($"{name}：详情点名电脑", Texts().Contains($"远 · {expired.Text}"), remoteFails);
        if (Handles(view).SingleOrDefault() is { } handle) Click(handle);
        Eq($"{name}：详情去处理哪个", target, hasB ? SettingsTarget.EditSubscription("b") : null);
    });
}

/// 拖动排序只改显示：默认关联、提醒、同步给别的电脑的内容、写给脚本的都不变。
public sealed class QuotaOrderTests : ChineseTests
{
    readonly string data = Temp();

    static string Add(AppState state, string provider, double used)
    {
        QuotaSource source = new() { Id = Guid.NewGuid().ToString(), Provider = provider };
        state.Add(source, null, new(null, DateTimeOffset.Now) { Windows = [new("weekly", Msg.Of("window.weekly"), used, DateTimeOffset.Now.AddDays(1), 7 * 86400)] });
        return source.Id;
    }

    /// 一段时间里不会变的写法，方便整个比较。
    static async Task<string> Fixed(AppState state)
    {
        var sent = JsonSerializer.Serialize(await ((ISyncHost)state).State());
        state.WritesStatusFile = false;
        state.WritesStatusFile = true;
        return string.Join('\n', sent, string.Join(' ', state.Added.Select(e => e.Id)), JsonSerializer.Serialize(state.Links()));
    }

    string[] Written(AppState state) => [.. J(File.ReadAllText(Path.Combine(data, "status.json"))).GetProperty("sources").EnumerateArray().Select(s => s.GetProperty("id").GetString()!)];

    [Fact] public void OnlyChangesTheDisplay() => SettingsWindowTests.OnWindowThread(async () =>
    {
        using var state = new AppState(data);
        // 两个 Claude 都没选过关联：本机日志归先添加的那个。
        string first = Add(state, "claude", 10), second = Add(state, "claude", 90), codex = Add(state, "codex", 50);
        var before = await Fixed(state);
        var script = Written(state);
        Assert.Equal(["claude"], state.Links()[first]);
        Assert.Empty(state.Links()[second]);
        // 没拖动过：面板上剩余最少的在前，订阅页按添加顺序。
        Assert.Equal([second, codex, first], state.Entries.Select(e => e.Id));
        Assert.Equal([first, second, codex], state.Listed.Select(e => e.Id));

        state.MoveQuota(2, 0);
        state.MoveQuota(1, 2);
        Assert.Equal([codex, second, first], state.Listed.Select(e => e.Id));
        Assert.Equal([codex, second, first], state.Entries.Select(e => e.Id));
        Assert.Equal([second, codex, first], state.LiveEntries.Select(e => e.Id)); // 信息条和托盘仍是剩余最少的在前
        Assert.Equal(before, await Fixed(state));
        Assert.Equal(script, Written(state));
        Assert.Equal(new[] { first, second, codex }.Select(id => SyncId.Source(state.Sync.Me, id)), script);
        await HistoryWritten(state);
    });

    [Fact] public void IsRememberedAndNewOnesGoLast() => SettingsWindowTests.OnWindowThread(async () =>
    {
        string first, second, third;
        using (var state = new AppState(data))
        {
            (first, second) = (Add(state, "claude", 10), Add(state, "codex", 20));
            state.MoveQuota(1, 0);
            await HistoryWritten(state);
        }
        using (var state = new AppState(data))
        {
            Assert.Equal([second, first], state.Listed.Select(e => e.Id));
            third = Add(state, "antigravity", 99);
            Assert.Equal([second, first, third], state.Entries.Select(e => e.Id));
            state.Remove(state.Original(second)!);
            await HistoryWritten(state);
        }
        using (var state = new AppState(data)) Assert.Equal([first, third], state.Listed.Select(e => e.Id));
        Assert.DoesNotContain(second, File.ReadAllText(Path.Combine(data, "settings.json")));
    });
}
