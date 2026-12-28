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

    static IEnumerable<T> Find<T>(DependencyObject root) where T : DependencyObject
    {
        for (var i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is T found) yield return found;
            foreach (var inner in Find<T>(child)) yield return inner;
        }
    }

    static Button Named(DependencyObject root, string name) => Find<Button>(root).First(b => System.Windows.Automation.AutomationProperties.GetName(b) == name);
    static void Click(Button button) => button.RaiseEvent(new RoutedEventArgs(System.Windows.Controls.Primitives.ButtonBase.ClickEvent));

    static AppState Open(string data)
    {
        File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(new Settings { Language = "zh-CN" }));
        return new(data);
    }

    static SettingsWindow Show(AppState state)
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
        foreach (var (pane, key) in new[] { (SettingsPane.LocalUsage, "usageSources.subtitle"), (SettingsPane.StatusBar, "settings.statusBar.subtitle"), (SettingsPane.Alerts, "settings.alerts.subtitle"), (SettingsPane.About, "settings.statusFile.title") })
        {
            window.Go(SettingsTarget.Of(pane));
            Assert.True(Shows(key), key);
        }
        window.Close();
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
