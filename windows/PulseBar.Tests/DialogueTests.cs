using System.Diagnostics;
using System.Text;
using static PulseBar.TestTools;

namespace PulseBar;

/// 问答式的程序：无论怎么结束，都不能卡住，也不能留下进程。
public sealed class DialogueTests : ChineseTests
{
    static readonly Dialogue dialogue = new([Encoding.UTF8.GetBytes("one\n"), Encoding.UTF8.GetBytes("two\n")],
        (index, output) => Encoding.UTF8.GetString(output).Contains(index == 0 ? "got one" : "got two") ? Progress.Next : Progress.Waiting);
    const string answer = "$a = [Console]::In.ReadLine(); [Console]::Out.WriteLine(\"got $a\"); $b = [Console]::In.ReadLine(); [Console]::Out.WriteLine(\"got $b\"); ";
    readonly string pids = Path.Combine(Temp(), "pids");

    /// 先写下自己的进程号；`child` 时再启动一个占着输出管道不放的子进程。
    Task<(int Code, byte[] Output, string Errors)> Run(string script, int seconds, bool child = false) => CommandLine.Converse("powershell.exe", "sh", Temp(), seconds, dialogue, [], "-NoProfile", "-Command",
        $"$ids = @($PID); {(child ? "$ids += (Start-Process ping.exe '-n 60 127.0.0.1' -NoNewWindow -PassThru).Id; " : "")}[IO.File]::WriteAllLines('{pids}', [string[]]$ids); {script}");

    void AllGone(int count)
    {
        var ids = File.ReadAllLines(pids).Select(int.Parse).ToList();
        Assert.Equal(count, ids.Count);
        Assert.DoesNotContain(ids, id => { try { using var p = Process.GetProcessById(id); return !p.HasExited; } catch (ArgumentException) { return false; } });
    }

    [Fact] public async Task SendsTheNextRequestAfterTheAnswerThenClosesInput()
    {
        var (code, output, _) = await Run(answer + "if ($null -eq [Console]::In.ReadLine()) { 'closed' }", 30);
        Eq("问答", (code, Encoding.UTF8.GetString(output).ReplaceLineEndings(" ").Contains("got one got two closed")), (0, true));
        AllGone(1);
    }

    /// 答完不肯退出，还带着子进程：全部结束，答案照用。
    [Fact] public async Task AnsweredButStuckProgramIsKilled()
    {
        var clock = Stopwatch.StartNew();
        var (_, output, _) = await Run(answer + "Start-Sleep 60", 40, child: true);
        Assert.Contains("got two", Encoding.UTF8.GetString(output));
        Assert.True(clock.Elapsed < TimeSpan.FromSeconds(30), $"{clock.Elapsed}");
        AllGone(2);
    }

    [Fact] public async Task SilentProgramTimesOutAndIsKilled()
    {
        var error = await Assert.ThrowsAsync<ProviderException>(() => Run("Start-Sleep 60", 8, child: true));
        Assert.Equal("error.tool.timeout", error.Msg.Key);
        AllGone(2);
    }

    /// 自己退出了，子进程还占着输出：不能一直等下去。
    [Fact] public async Task ChildHoldingTheOutputDoesNotHangUs()
    {
        await Assert.ThrowsAsync<ProviderException>(() => Run("exit 3", 8, child: true));
        AllGone(2);
    }

    /// 已经不读输入的程序，写进去会失败；原因在它的退出码和 stderr 里。
    [Fact] public async Task ProgramThatStopsListeningReportsItsError()
    {
        var (code, _, errors) = await Run("[Console]::OpenStandardInput().Close(); [Console]::Out.WriteLine('got one'); Start-Sleep 1; [Console]::Error.WriteLine('unknown option'); exit 3", 30);
        Eq("退出", (code, errors.Trim()), (3, "unknown option"));
    }

    /// npm 装的命令是 .cmd。用户给 cmd 设了自动运行的命令时（常见的是 `chcp 65001`），它的输出不能混进结果，所以要带 /d；路径和参数里可以有空格。
    [Fact] public async Task BatchFileRunsWithoutAutoRun()
    {
        var tool = Path.Combine(Directory.CreateDirectory(Path.Combine(Temp(), "a b (c) & d")).FullName, "tool.cmd");
        File.WriteAllText(tool, "@echo %~1^|%~2^|%NAME%\r\n@echo \"%CMDCMDLINE:\"=%\" | find /i \" /d \" >nul && echo skipped\r\n@exit /b 4\r\n");
        var (code, output, _) = await CommandLine.Run(tool, "tool", Temp(), 30, [("NAME", "value")], "usage", "x y");
        Eq("输出", (code, output.ReplaceLineEndings("/").Replace(" /", "/")), (4, "usage|x y|value/skipped/"));
    }
}
