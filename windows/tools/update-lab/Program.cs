using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Windows;
using Microsoft.Data.Sqlite;
using Velopack;
using Velopack.Sources;

namespace PulseBar.UpdateLab;

/// 没有窗口的测试应用。做什么由数据目录里的 lab.json 决定，经过写进同一目录的 log.txt。
static class Program
{
    sealed record Plan(string Releases, bool Update = false, bool Verify = true, bool Scan = false, bool Hang = false, int StaySeconds = 2);

    /// 数据目录和安装目录（%LOCALAPPDATA%\top.pulsebar.updatelab）不同名，和正式版的安排一样。
    static readonly string data = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "PulseBarUpdateLab");
    static readonly string version = typeof(Program).Assembly.GetName().Version!.ToString(3);
    static readonly RunKeyLogin login = new(Environment.ProcessPath!, @"Software\PulseBarUpdateLab\CurrentVersion");

    static void Log(string text)
    {
        Directory.CreateDirectory(data);
        File.AppendAllText(Path.Combine(data, "log.txt"), $"{DateTime.Now:HH:mm:ss.fff} v{version} {Environment.ProcessId} {text}\n");
    }

    [STAThread]
    static void Main(string[] args)
    {
        var restarted = false;
        VelopackApp.Build()
            .SetAutoApplyOnStartup(!args.Contains("--no-auto"))
            .OnAfterUpdateFastCallback(v => Log($"hook updated {v}"))
            .OnBeforeUninstallFastCallback(v => { login.Unregister(); Log($"hook uninstall {v}"); })
            .OnRestarted(_ => restarted = true)
            .Run();

        var plan = JsonSerializer.Deserialize<Plan>(File.ReadAllText(Path.Combine(data, "lab.json")))!;
        Log($"start restarted={restarted} args=[{string.Join(' ', args)}] login={login.Status} apiKey={SecretStore.Read("update-lab-key") ?? "-"} syncCode={SecretStore.Read("update-lab-sync") ?? "-"} path={Environment.ProcessPath}");
        if (args.Contains("--prepare")) { login.Register(); SecretStore.Save("update-lab-key", "key-1"); SecretStore.Save("update-lab-sync", "code-1"); Log("prepared"); }

        var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
        app.Startup += async (_, _) =>
        {
            if (plan.Scan) _ = Task.Run(Scan);
            if (plan.Update && !restarted) await Update(plan); else await Task.Delay(TimeSpan.FromSeconds(plan.StaySeconds));
            app.Shutdown();
        };
        app.Run();
        Log("exit");
        if (plan.Hang && !restarted) Thread.Sleep(Timeout.Infinite);
    }

    static async Task Update(Plan plan)
    {
        using var stream = typeof(Program).Assembly.GetManifestResourceStream("update-key.pem")!;
        IUpdateSource source = plan.Verify ? new SignedReleases(plan.Releases, new StreamReader(stream).ReadToEnd()) : new SimpleWebSource(plan.Releases + "/latest/download");
        var manager = new UpdateManager(source);
        try
        {
            var watch = Stopwatch.StartNew();
            var update = await manager.CheckForUpdatesAsync();
            Log($"check {update?.TargetFullRelease.Version.ToString() ?? "none"} deltas={update?.DeltasToTarget.Length}");
            if (update is null) return;
            await manager.DownloadUpdatesAsync(update);
            Log($"downloaded {watch.ElapsedMilliseconds} ms");
            // 不用 ApplyUpdatesAndRestart：它直接结束进程，走不到应用自己的退出步骤。
            manager.WaitExitThenApplyUpdates(update, silent: true, restart: true, ["--updated"]);
        }
        catch (Exception e) { Log($"failed {e.GetType().Name}: {e.Message.ReplaceLineEndings(" ")}"); }
    }

    /// 像扫描日志那样不停地写库，每批 200 行一个事务。
    static void Scan()
    {
        SQLitePCL.Batteries_V2.Init();
        using var db = new SqliteConnection($"Data Source={Path.Combine(data, "scan.sqlite")}");
        db.Open();
        void Run(string sql) { using var c = db.CreateCommand(); c.CommandText = sql; c.ExecuteNonQuery(); }
        Run("PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS t(batch INTEGER, n INTEGER)");
        while (true) Run("BEGIN; WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM s WHERE n<200) INSERT INTO t SELECT (SELECT coalesce(max(batch),0)+1 FROM t), n FROM s; COMMIT");
    }
}
