using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Velopack;

namespace PulseBar;

/// 参数：
///   --data 目录        改用别的数据目录（测试时隔离真实数据）
///   --demo             用演示数据，不读凭据和日志、不联网
///   --snapshot 目录    用演示数据把各界面存成 PNG 后退出，可加 --shared（多台电脑）、--light、--dpi 1.5（屏幕缩放）、--size Small|Large、--lang en-US
///   --allow-firewall   由“允许局域网连接”按钮提权启动：在 Windows 防火墙里放行后退出
///   --bench 文件       测内存和弹窗打开速度，写入文件后退出
///   --scan 文件        只扫描本机日志，把各来源的合计写入文件后退出
static class Program
{
    static string? Option(string[] args, string name) => Array.IndexOf(args, name) is >= 0 and var i && i + 1 < args.Length ? args[i + 1] : null;

    [STAThread]
    static void Main(string[] args)
    {
        // 要在最前面：安装和卸载时 Velopack 会带参数启动应用，处理完就退出。下载好的更新只在用户点了以后装，启动时不装。
        VelopackApp.Build().SetAutoApplyOnStartup(false).OnBeforeUninstallFastCallback(_ => RemoveTraces()).Run();
        if (args is [Firewall.AllowArgument]) { Environment.ExitCode = Firewall.Allow(Environment.ProcessPath!); return; }
        var launched = Process.GetCurrentProcess().StartTime;
        // 弹窗小、画面简单，用 CPU 画就够快，省下显卡驱动占的内存。
        RenderOptions.ProcessRenderMode = args.Contains("--gpu") ? RenderMode.Default : RenderMode.SoftwareOnly;
        var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        var data = Option(args, "--data") ?? AppState.DefaultDirectory;

        if (Option(args, "--snapshot") is { } output) { Snapshot(Option(args, "--lang"), output, data, args.Contains("--shared"), light: args.Contains("--light"), double.Parse(Option(args, "--dpi") ?? "1"), Enum.Parse<PanelSize>(Option(args, "--size") ?? "Normal")); return; }

        using var single = new Mutex(true, App.Name + ".SingleInstance", out var first);
        if (!first && Option(args, "--data") is null) return;

        using var state = args.Contains("--demo") ? AppState.CreateDemo(data, args.Contains("--shared")) : new AppState(data);
        if (Option(args, VelopackEngine.UpdatedTo) is { } target && AppVersion.Parse(target) is { } version) state.Updates.NotReplaced(version);
        if (Option(args, "--scan") is { } report)
        {
            app.Startup += async (_, _) => { var watch = Stopwatch.StartNew(); await state.RefreshUsage(); WriteScan(report, state, watch); app.Shutdown(); };
            app.Run();
            return;
        }

        var dock = new DockController(state);
        // 演示和测试实例不占用快捷键。
        using var hotKey = state.Demo || Option(args, "--data") is not null ? null : new HotKeyCenter(state, dock.Toggle);
        var tray = new Tray(state, dock.Toggle, ("popover.refresh", () => state.Refresh(true)), ("popover.settings", () => dock.ShowSettings(SettingsTarget.LastPane)), ("popover.quit", app.Shutdown));
        app.Startup += (_, _) => { dock.Start(); if (!state.Demo) state.Start(); };
        if (Option(args, "--bench") is { } bench) app.Startup += async (_, _) => { await Bench(bench, launched, state, dock); app.Shutdown(); };
        app.Run();
        Task.Run(state.Sync.Stop).Wait(); // 撤掉广播，别的电脑马上看到它离开
        dock.Dispose();
        tray.Dispose();
    }

    /// 卸载时撤掉登录项和通知的登记。数据和凭据留着，重装后还能用。
    static void RemoveTraces()
    {
        var login = new RunKeyLogin(Environment.ProcessPath!);
        if (login.Status != LoginStatus.Off) login.Unregister();
        ToastNotifier.Unregister();
        CliRegistration.Current().Set(false);
    }

    static void WriteScan(string path, AppState state, Stopwatch watch)
    {
        var days = UsageSummary.DayCount;
        File.WriteAllText(path, JsonSerializer.Serialize(new
        {
            seconds = watch.Elapsed.TotalSeconds, Error = state.Error?.Text, Unreadable = state.Unreadable.ToDictionary(u => u.Key, u => u.Value.Text),
            status = state.UsageStatus.ToDictionary(s => s.Key, s => new { s.Value.Logs, s.Value.BadLines, s.Value.Failures, LastError = s.Value.LastError?.Text }),
            sources = state.Usage.Groups(days).Select(g => new { g.Source.Id, g.Totals.Input, g.Totals.Output, g.Totals.CacheRead, g.Totals.CacheWrite, g.Totals.Cost, g.Totals.Unpriced }),
        }, new JsonSerializerOptions { WriteIndented = true }));
    }

    static async Task Bench(string path, DateTime launched, AppState state, DockController dock)
    {
        List<string> lines = [$"启动到托盘就绪 {(DateTime.Now - launched).TotalMilliseconds:0} ms"];
        void Memory(string label)
        {
            using var p = Process.GetCurrentProcess();
            lines.Add($"{label}：私有 {p.PrivateMemorySize64 / 1048576.0:0.0} MB，工作集 {p.WorkingSet64 / 1048576.0:0.0} MB，托管堆 {GC.GetTotalMemory(false) / 1048576.0:0.0} MB，CPU 累计 {p.TotalProcessorTime.TotalSeconds:0.00} s");
        }
        await Task.Delay(1000);
        while (state.Scan is not null) await Task.Delay(500);
        await Task.Delay(4000);
        Memory("待机（还没开过弹窗）");
        async Task<double> Open(PopoverView.Page page)
        {
            var watch = Stopwatch.StartNew();
            dock.Open();
            dock.View.Pinned = true; // 测的时候鼠标不在面板上，免得自己收回
            if (page != PopoverView.Page.Quotas) dock.View.Show(page);
            await dock.View.Dispatcher.InvokeAsync(() => { }, DispatcherPriority.ContextIdle); // 布局和绘制都做完
            return watch.Elapsed.TotalMilliseconds;
        }
        foreach (var page in new[] { PopoverView.Page.Quotas, PopoverView.Page.Usage })
        {
            List<double> times = [];
            for (var i = 0; i < 4; i++)
            {
                times.Add(await Open(page));
                await Task.Delay(900);
                if (i == 3) Memory($"{page} 页打开时");
                dock.Close();
                await Task.Delay(300);
            }
            lines.Add($"{page} 页打开：首次 {times[0]:0} ms，之后 {times.Skip(1).Min():0}–{times.Skip(1).Max():0} ms");
        }
        await Task.Delay(6000);
        Memory("收起弹窗 6 秒后");
        using var process = Process.GetCurrentProcess();
        var before = process.TotalProcessorTime;
        var touched = false; // 鼠标碰到细条会打开面板，这时的数字不算待机
        for (var i = 0; i < 100; i++) { await Task.Delay(100); touched |= dock.IsOpen; }
        process.Refresh();
        lines.Add($"待机 10 秒用掉 CPU {(process.TotalProcessorTime - before).TotalMilliseconds:0} ms{(touched ? "（期间面板被打开过，不算数）" : "")}");
        Memory("待机 16 秒后");
        File.WriteAllLines(path, lines);
    }

    static void Snapshot(string? language, string output, string data, bool shared, bool light, double dpi, PanelSize size)
    {
        Directory.CreateDirectory(output);
        Theme.Dark = !light;
        var state = AppState.CreateDemo(data, shared);
        I18n.Use(language);
        void Store(Visual visual, Size size, string name)
        {
            var bitmap = new RenderTargetBitmap((int)(size.Width * dpi), (int)(size.Height * dpi), 96 * dpi, 96 * dpi, PixelFormats.Pbgra32);
            bitmap.Render(visual);
            using var file = File.Create(Path.Combine(output, name + ".png"));
            new PngBitmapEncoder { Frames = { BitmapFrame.Create(bitmap) } }.Save(file);
        }
        void Save(string name, PopoverView.Page page, string? detail, bool full, LinkedUsage.Range range = LinkedUsage.Range.SevenDays, bool picking = false)
        {
            var view = new PopoverView(state) { FullHeight = full, UsageRange = range };
            view.SetZoom(DockLayout.Zoom(size), dpi);
            view.Usage.Picker.Open = picking;
            view.Show(page, detail);
            if (!full) view.Height = DockLayout.PanelHeight;
            view.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
            view.Arrange(new(view.DesiredSize));
            view.UpdateLayout();
            // 圆环动画的终点。
            void Finish(DependencyObject o) { if (o is Growing g) g.BeginAnimation(Growing.ProgressProperty, null); for (var i = 0; i < VisualTreeHelper.GetChildrenCount(o); i++) Finish(VisualTreeHelper.GetChild(o, i)); }
            Finish(view);
            view.UpdateLayout();
            view.Dispatcher.Invoke(() => { }, DispatcherPriority.ContextIdle);
            Store(view, view.DesiredSize, name); // 按屏幕的实际像素存，不要另外放大，否则看不出小字糊
        }
        void Card(string name, List<QuotaEntry> entries, UsageSummary usage, double room)
        {
            var card = TrayCard.Build(entries, usage, room, dpi);
            card.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
            card.Arrange(new(card.DesiredSize));
            card.UpdateLayout();
            Store(card, card.DesiredSize, name);
        }
        Card("tray-card", [.. state.LiveEntries.Where(e => e.Source.Provider is "claude" or "antigravity" or "codex" or "kimi" or "glm" or "minimax")], state.StripUsage, 1000);
        Card("tray-card-many", state.LiveEntries, state.StripUsage, 1000);
        Card("tray-card-cut", state.LiveEntries, state.StripUsage, 400);
        Card("tray-card-empty", [], UsageSummary.Empty, 1000);
        Save("quotas", PopoverView.Page.Quotas, null, false);
        Save("quotas-all", PopoverView.Page.Quotas, null, true);
        Save("quota-detail", PopoverView.Page.Quotas, "claude", true);
        foreach (var range in Enum.GetValues<LinkedUsage.Range>()) Save($"quota-detail-usage-{range.ToString().ToLowerInvariant()}", PopoverView.Page.Quotas, "claude", true, range);
        Save("quota-detail-glm", PopoverView.Page.Quotas, "glm", true);
        Save("quota-detail-pools", PopoverView.Page.Quotas, "antigravity", true);
        Save("quota-detail-balance", PopoverView.Page.Quotas, "deepseek", true);
        foreach (var id in new[] { "ollama", "copilot", "factory", "stepfun", "moonshot", "bailian", "grokcli", "qoder", "muse", "xai", "openaiapi" }) Save("quota-detail-" + id, PopoverView.Page.Quotas, id, true);
        Save("usage", PopoverView.Page.Usage, null, true);
        // 本月、按周画的自选日期（日历展开着）。
        state.ShowPeriod(UsagePeriod.ThisMonth);
        Save("usage-month", PopoverView.Page.Usage, null, true);
        var until = DateOnly.FromDateTime(Clock.Today);
        state.ShowPeriod(UsagePeriod.Custom(until.AddDays(-100), until.AddDays(-3)));
        Save("usage-custom", PopoverView.Page.Usage, null, true, picking: true);
        state.ShowPeriod(null);
        if (shared) foreach (var (e, i) in state.Entries.Where(e => e.Merged!.Devices.Any(d => !d.IsLocal)).Select((e, i) => (e, i))) Save($"quota-detail-shared-{i}", PopoverView.Page.Quotas, e.Id, true);
        // 窗口放在屏幕外面，不抢焦点。
        var window = new SettingsWindow(state) { WindowStartupLocation = WindowStartupLocation.Manual, Left = -20000, Top = 0, ShowActivated = false, ShowInTaskbar = false };
        window.Show();
        void Shot(string name, Action prepare)
        {
            prepare();
            window.UpdateLayout();
            window.Dispatcher.Invoke(() => { }, DispatcherPriority.ContextIdle);
            var content = (FrameworkElement)window.Content;
            var drawing = new DrawingVisual();
            using (var dc = drawing.RenderOpen())
            {
                dc.DrawRectangle(window.Background, null, new(content.RenderSize));
                dc.DrawRectangle(new VisualBrush(content), null, new(content.RenderSize));
            }
            Store(drawing, content.RenderSize, name);
        }
        // 各页和添加页，默认大小和最小窗口各一张；添加页再截一张全的。
        List<(string Name, SettingsTarget Target)> pages = [.. Enum.GetValues<SettingsPane>().Select(p => (p.ToString().ToLowerInvariant(), SettingsTarget.Of(p))), ("add", SettingsTarget.AddSubscription)];
        var normal = (window.Width, window.Height);
        foreach (var (name, target) in pages) Shot("settings-" + name, () => window.Go(target));
        (window.Width, window.Height) = (window.MinWidth, window.MinHeight);
        foreach (var (name, target) in pages) Shot($"settings-{name}-min", () => window.Go(target));
        (window.Width, window.Height) = (normal.Width, 1240);
        Shot("settings-add-full", () => window.Go(SettingsTarget.AddSubscription));
        Shot("settings-add-search", () => window.Go(SettingsTarget.AddSubscription, "openai"));
        if (shared) foreach (var firewall in new[] { FirewallState.NoRule, FirewallState.Managed }) { state.Firewall = firewall; Shot("settings-devices-" + firewall.ToString().ToLowerInvariant(), () => window.Go(SettingsTarget.Of(SettingsPane.Devices))); }
        foreach (var id in new[] { "claude", "glm", "antigravity", "grokbot", "openrouter", "mimo", "ark", "moonshot", "factory", "stepfun", "copilot", "mistral", "xai", "sakana", "commandcode", "bailian", "qwencloud", "grokcli", "qoder", "muse", "openaiapi", "claudeapi" }) Shot("add-" + id, () => QuotaEditor.Open(window, state, ProviderInfo.All.First(p => p.Id == id), null));
        Shot("add-usage", () => UsageEditor.Open(window, state, null));
        // 固定几个窗口：信息条横排、竖排，和设置页里的列表。
        foreach (var (id, index) in new[] { ("codex", 1), ("claude", 0) }) { var entry = state.PinChoices.First(e => e.Source.Provider == id); state.TogglePin(entry, entry.State.Snapshot!.Windows[index]); }
        state.Strip.Count = 5;
        foreach (var wide in new[] { true, false })
        {
            var strip = UI.Box(Strip.Build(state, wide), Color.FromRgb(0x0E, 0x10, 0x15), new(9), 8);
            strip.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
            strip.Arrange(new(strip.DesiredSize));
            strip.UpdateLayout();
            Store(strip, strip.DesiredSize, wide ? "strip-wide" : "strip-tall");
        }
        Shot("settings-statusbar-pins", () => window.Go(SettingsTarget.Of(SettingsPane.StatusBar)));
        window.Close();
        File.WriteAllBytes(Path.Combine(output, "tray.png"), Tray.Render(64, "12", Theme.Orange, true));
    }
}
