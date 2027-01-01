using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using static PulseBar.SettingsWindowTests;
using static PulseBar.TestTools;

namespace PulseBar;

public sealed class CliRegistrationTests : ChineseTests
{
    sealed class Profile(string? path) : ICommandEnvironment
    {
        public CommandPath Value = new(path, null);
        public string MachinePath { get; set; } = "";
        public string ProcessPath { get; set; } = "";
        public bool Denied;
        public CommandPath Read() => Value;
        public void Write(CommandPath before, CommandPath after)
        {
            Assert.Equal(Value, before);
            if (Denied) throw new UnauthorizedAccessException();
            Value = after;
        }
    }

    static string Bundle()
    {
        var folder = Path.Combine(Temp(), "PulseBar test", "current");
        var bin = Directory.CreateDirectory(Path.Combine(folder, "cli")).FullName;
        File.WriteAllText(Path.Combine(bin, "pulsebar.exe"), "v1");
        return folder;
    }

    [Fact] public void PreservePathAndFollowAnInPlaceUpdate()
    {
        var root = Bundle();
        var old = $"\"{Temp()}\";;%TEMP%\\unexpanded;";
        var profile = new Profile(old);
        var cli = new CliRegistration(root, profile);
        cli.Set(true);
        Assert.True(cli.Registered);
        Assert.Equal(old + ";" + Path.Combine(root, "cli"), profile.Value.UserPath);
        cli.Set(true);
        File.WriteAllText(cli.Executable, "v2");
        var upgraded = new CliRegistration(root, profile);
        Assert.True(upgraded.Registered);
        var extra = Temp();
        profile.Value = profile.Value with { UserPath = profile.Value.UserPath + ";" + extra };
        upgraded.Set(false);
        Assert.Equal(new CommandPath(old + ";" + extra, null), profile.Value);
        Assert.Equal("v2", File.ReadAllText(cli.Executable));
        profile.ProcessPath = Path.Combine(root, "cli");
        upgraded.Set(true);
        Assert.True(upgraded.Registered);
        upgraded.Set(false);
        profile.MachinePath = profile.ProcessPath;
        upgraded.Set(true);
        Assert.Equal("win.cli.conflict", upgraded.Problem?.Key);
    }

    [Fact] public void NeverAdoptAnExistingEntryOrCommand()
    {
        var root = Bundle();
        foreach (var existing in new[] { Path.Combine(root, "cli"), "\"" + Path.Combine(root, "CLI") + "\\\"" })
        {
            var profile = new Profile(existing);
            var cli = new CliRegistration(root, profile);
            cli.Set(true);
            Assert.Equal("win.cli.conflict", cli.Problem?.Key);
            cli.Set(false);
            Assert.Equal(new CommandPath(existing, null), profile.Value);
        }
        foreach (var ext in new[] { ".exe", ".cmd", ".bat", ".ps1", ".com" })
        {
            var other = Temp();
            File.WriteAllText(Path.Combine(other, "PulseBar" + ext), "");
            var profile = new Profile(null) { ProcessPath = other };
            var cli = new CliRegistration(root, profile);
            cli.Set(true);
            Assert.Equal("win.cli.conflict", cli.Problem?.Key);
            Assert.Equal(new CommandPath(null, null), profile.Value);
        }
    }

    [Fact] public void MissingBundleAndDeniedWritesLeaveTheProfileAlone()
    {
        var root = Bundle();
        var profile = new Profile(null) { Denied = true };
        var cli = new CliRegistration(root, profile);
        cli.Set(true);
        Assert.Equal("win.cli.failed", cli.Problem?.Key);
        Assert.Null(profile.Value.UserPath);
        profile.Denied = false;
        cli.Set(true);
        Assert.True(cli.Registered);
        File.Delete(cli.Executable);
        cli.Set(false);
        Assert.Null(profile.Value.UserPath);
        cli.Set(true);
        Assert.Equal("win.cli.failed", cli.Problem?.Key);
        Assert.Null(profile.Value.UserPath);
    }

    [Fact] public void SettingsRegisterAndRevokeIndependentlyOfExport() => OnWindowThread(async () =>
    {
        var data = Temp();
        var profile = new Profile(Temp());
        var original = profile.Value;
        using var state = new AppState(data) { Command = new(Bundle(), profile) };
        var window = Show(state);
        try
        {
            window.Go(SettingsTarget.Of(SettingsPane.Advanced));
            foreach (var language in I18n.Languages)
            {
                state.Language = language;
                window.UpdateLayout();
                await Dispatcher.Yield(DispatcherPriority.ContextIdle);
                Assert.Contains(Find<TextBlock>(window), label => label.Text == state.Command.Executable);
                Assert.True(Named(window, I18n.t("win.cli.install")).IsEnabled);
                Assert.True(Named(window, I18n.t("settings.agentGuide.copy")).IsEnabled);
                if (language is "zh-CN" or "en-US") Capture(window, language + "-off");
                Click(Named(window, I18n.t("win.cli.install")));
                window.UpdateLayout();
                Assert.True(state.Command.Registered);
                Assert.False(state.WritesStatusFile);
                Click(Named(window, I18n.t("settings.statusFile.title")));
                window.UpdateLayout();
                Assert.True(state.ExportsBalances);
                Assert.True(File.Exists(Path.Combine(data, "status.json")));
                if (language is "zh-CN" or "en-US") Capture(window, language + "-on");
                Click(Named(window, I18n.t("win.cli.remove")));
                window.UpdateLayout();
                Assert.Equal(original, profile.Value);
                Assert.True(state.WritesStatusFile);
                Click(Named(window, I18n.t("settings.statusFile.title")));
                window.UpdateLayout();
                Assert.False(File.Exists(Path.Combine(data, "status.json")));
            }
        }
        finally { window.Close(); }
    });

    [Fact] public void LegacyConsentAndUnverifiedCleanupAreVisible() => OnWindowThread(async () =>
    {
        var data = Temp();
        var path = Path.Combine(data, "status.json");
        File.WriteAllText(Path.Combine(data, "settings.json"), """{"Language":"zh-CN","StatusFile":true}""");
        File.WriteAllText(path, "unverified");
        using var state = new AppState(data) { Command = new(Bundle(), new Profile(null)) };
        var window = Show(state);
        try
        {
            window.Go(SettingsTarget.Of(SettingsPane.Advanced));
            window.UpdateLayout();
            await Dispatcher.Yield(DispatcherPriority.ContextIdle);
            Assert.Contains(Find<TextBlock>(window), label => label.Text == I18n.t("settings.statusFile.legacy"));
            Capture(window, "zh-CN-legacy");
            using (File.OpenRead(path))
            {
                state.UpdateStatusFile();
                Click(Named(window, I18n.t("settings.statusFile.title")));
            }
            window.UpdateLayout();
            Assert.Contains(Find<TextBlock>(window), label => label.Text == I18n.t("settings.statusFile.unverified"));
            Assert.Equal(1, SettingsWindow.Problems(state, SettingsPane.Advanced));
            Assert.Equal(0, SettingsWindow.Problems(state, SettingsPane.About));
            Assert.Equal("unverified", File.ReadAllText(path));
            Capture(window, "zh-CN-unverified");
        }
        finally { window.Close(); }
    });

    // 和 --snapshot 一样渲染离屏的真实 WPF 窗口，仅在要求截图时保存。
    static void Capture(Window window, string name)
    {
        if (Environment.GetEnvironmentVariable("PB_CLI_SCREENSHOTS") is not { } folder) return;
        Directory.CreateDirectory(folder);
        var content = (FrameworkElement)window.Content;
        var size = content.RenderSize;
        var drawing = new DrawingVisual();
        using (var dc = drawing.RenderOpen())
        {
            dc.DrawRectangle(window.Background, null, new(size));
            dc.DrawRectangle(new VisualBrush(content), null, new(size));
        }
        var bitmap = new RenderTargetBitmap((int)size.Width, (int)size.Height, 96, 96, PixelFormats.Pbgra32);
        bitmap.Render(drawing);
        using var file = File.Create(Path.Combine(folder, name + ".png"));
        new PngBitmapEncoder { Frames = { BitmapFrame.Create(bitmap) } }.Save(file);
    }
}
