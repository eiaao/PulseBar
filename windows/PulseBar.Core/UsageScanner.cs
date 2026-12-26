using System.Diagnostics;
using System.Runtime.ExceptionServices;
using System.Text;

namespace PulseBar;

/// WSL 里的目录通过 \\wsl.localhost 只读访问。访问没在运行的发行版会把它启动，所以每次先查。
public static class Wsl
{
    public static IReadOnlySet<string> Running()
    {
        try
        {
            var start = new ProcessStartInfo(Path.Combine(Environment.SystemDirectory, "wsl.exe"), "--list --running --quiet")
            { RedirectStandardOutput = true, UseShellExecute = false, CreateNoWindow = true, StandardOutputEncoding = Encoding.Unicode };
            start.Environment.Remove("WSL_UTF8"); // 从设了它的程序里启动时会继承，输出就变成 UTF-8；不设时各版本都输出 UTF-16
            using var process = Process.Start(start)!;
            var text = process.StandardOutput.ReadToEndAsync();
            if (!text.Wait(5000)) { process.Kill(); return new HashSet<string>(); }
            return text.Result.Split('\n', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)
                .Where(d => !d.StartsWith("docker-desktop")).ToHashSet();
        }
        catch (System.ComponentModel.Win32Exception) { return new HashSet<string>(); } // 没装 WSL
    }

    /// `\\wsl.localhost\发行版\…` 里的发行版名字；不是 WSL 目录时为空。
    public static string? DistroOf(string path) => path.Split('\\') is ["", "", var host, { Length: > 0 } distro, ..] && host.ToLowerInvariant() is "wsl.localhost" or "wsl$" ? distro : null;

    public static IEnumerable<string> Homes(string distro)
    {
        try { return Directory.GetDirectories($@"\\wsl.localhost\{distro}\home"); }
        catch (IOException) { return []; }
        catch (UnauthorizedAccessException) { return []; }
    }
}

/// 找出变化的日志，读取并写进 UsageStore。调用方保证同一时间只跑一轮。
public sealed class UsageScanner(UsageStore store)
{
    /// 这轮列出了目录的来源：它们统计完整到这轮开始的时刻。
    public HashSet<string> Listed { get; } = [];

    /// 返回列不出目录的来源和原因；它们不影响其他来源。
    public Dictionary<string, Msg> Scan(IEnumerable<UsageSource> sources, IReadOnlySet<string> runningDistros, Action<int, int>? onProgress = null, bool rereadAll = false)
    {
        List<(UsageLog Log, LogProgress? Previous)> jobs = [];
        Dictionary<string, Msg> unreadable = [];
        foreach (var source in sources)
        {
            if (source.Distro is { } distro && !runningDistros.Contains(distro)) continue; // 保留已有统计
            List<UsageLog> logs;
            try
            {
                // 用户指定的目录没了，多半是盘没挂上或搬走了，不能当成统计完整。内置来源没有目录只是没装。
                if (source.Custom && !Directory.Exists(Path.Combine(source.Root, "projects"))) { unreadable[source.Id] = Msg.Of("usageSources.directoryMissing"); continue; }
                logs = Logs(source);
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { unreadable[source.Id] = Msg.Of("error.usage.readDirectory", ("path", source.Root), ("reason", Msg.Reason(e))); continue; }
            Listed.Add(source.Id);
            var states = store.LogStates(source);
            foreach (var log in logs)
            {
                var known = states.TryGetValue(log.Id, out var state);
                if (!rereadAll && known && !state.Failed && state.Progress.ParserVersion == log.Source.ParserVersion && state.Progress.Path == log.Path
                    && state.Progress.Signature?.SameContent(log.Signature) == true) continue;
                jobs.Add((log, known && !rereadAll ? state.Progress : null));
            }
        }
        // 从最近的日志开始，首次建库时先看到今天和本周的数字。
        jobs.Sort((a, b) => b.Log.Signature.Mtime.CompareTo(a.Log.Signature.Mtime));
        var done = 0;
        void Read((UsageLog Log, LogProgress? Previous) job)
        {
            LogReadResult? result = null;
            Msg? failure = null;
            try { result = job.Log.Source.Kind switch { LogKind.Claude => ClaudeLogReader.Read(job.Log, job.Previous), LogKind.Codex => CodexLogReader.Read(job.Log, job.Previous), LogKind.Copilot => CopilotLogReader.Read(job.Log, job.Previous), LogKind.Kimi => KimiLogReader.Read(job.Log, job.Previous), LogKind.OpenCode => OpenCodeLogReader.Read(job.Log, job.Previous), _ => AgyLogReader.Read(job.Log) }; }
            catch (EndOfStreamException) { failure = Msg.Of(job.Log.Path.EndsWith(".zst") ? "error.usage.incompleteZstd" : "error.usage.changedWhileReading"); }
            catch (ZstdSharp.ZstdException e) { failure = Msg.Of("error.usage.zstd", ("reason", e.Message)); }
            catch (Exception e) when (e is MsgException or Microsoft.Data.Sqlite.SqliteException) { failure = Msg.From(e); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { failure = Msg.Of("error.usage.readLog", ("reason", Msg.Reason(e))); }
            lock (store)
            {
                if (result is not null) store.Commit(result, job.Log); else store.RecordFailure(failure!, job.Log);
                onProgress?.Invoke(++done, jobs.Count);
            }
        }
        try { Parallel.ForEach(jobs, new ParallelOptions { MaxDegreeOfParallelism = 4 }, Read); }
        catch (AggregateException e) { ExceptionDispatchInfo.Throw(e.InnerExceptions[0]); } // 写库出错时调用方要看到原来的错误
        return unreadable;
    }

    static List<UsageLog> Logs(UsageSource source)
    {
        if (source.Kind == LogKind.Claude)
        {
            var root = Path.Combine(source.Root, "projects");
            return Files(source, root).Where(f => f.Name.EndsWith(".jsonl"))
                .Select(f => new UsageLog(source, Path.GetRelativePath(root, f.FullName).Replace('\\', '/'), f.FullName, Signature(f))).ToList();
        }
        if (source.Kind == LogKind.Agy)
            return Files(source, Path.Combine(source.Root, "conversations")).Where(f => f.Name.EndsWith(".db")).Select(f => new UsageLog(source, f.Name, f.FullName, FileSignature.Database(f.FullName))).ToList();
        // <会话>/events.jsonl。会话目录里还有快照、附件等，不往下看。
        if (source.Kind == LogKind.Copilot) return Nested("session-state", 1, "events.jsonl");
        // <工作区>/<会话>/agents/<代理>/wire.jsonl
        if (source.Kind == LogKind.Kimi) return Nested("sessions", 4, "wire.jsonl");
        // 所有会话都在一个库里。
        if (source.Kind == LogKind.OpenCode) return Path.Combine(source.Root, "opencode.db") is var path && File.Exists(path) ? [new(source, "opencode.db", path, FileSignature.Database(path))] : [];
        List<UsageLog> Nested(string folder, int depth, string name)
        {
            var root = Path.Combine(source.Root, folder);
            return [.. Files(source, root, depth).Where(f => f.Name == name && f.DirectoryName != root)
                .Select(f => new UsageLog(source, Path.GetRelativePath(root, f.DirectoryName!).Replace('\\', '/'), f.FullName, Signature(f)))];
        }
        // 压缩和归档只改后缀和目录，文件名不变。两份同时存在时以 .jsonl 为准。
        Dictionary<string, UsageLog> byId = [];
        foreach (var folder in new[] { "sessions", "archived_sessions" })
            foreach (var f in Files(source, Path.Combine(source.Root, folder)))
            {
                var zst = f.Name.EndsWith(".jsonl.zst");
                if (!zst && !f.Name.EndsWith(".jsonl")) continue;
                var id = f.Name[..^(zst ? 10 : 6)];
                if (zst && byId.ContainsKey(id)) continue;
                byId[id] = new(source, id, f.FullName, Signature(f));
            }
        return [.. byId.Values];
    }

    /// 目录不存在表示没装这个工具，不算错误。`depth`：最多往下看几层目录。
    static IEnumerable<FileInfo> Files(UsageSource source, string root, int depth = int.MaxValue)
    {
        var directory = new DirectoryInfo(root);
        if (!directory.Exists) yield break;
        var options = new EnumerationOptions { RecurseSubdirectories = true, MaxRecursionDepth = depth, IgnoreInaccessible = false, AttributesToSkip = FileAttributes.ReparsePoint };
        foreach (var file in directory.EnumerateFiles("*", options))
        {
            // NTFS 目录项里的大小在文件被别的程序开着写时可能是旧的，正在写的日志要单独再查一次。
            if (source.Distro is null && file.Name.EndsWith(".jsonl")) file.Refresh();
            if (file.Exists) yield return file; // 列目录期间文件被移走，下轮会在新位置看到
        }
    }

    static FileSignature Signature(FileInfo f) => new(f.Length, f.LastWriteTimeUtc.Ticks);
}
