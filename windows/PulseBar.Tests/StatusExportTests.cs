using System.Text.Json;
using System.Windows.Threading;
using static PulseBar.TestTools;

namespace PulseBar;

public sealed class StatusExportTests : ChineseTests
{
    [Fact] public void ErrorFollowsTheSelectedMember()
    {
        var local = new QuotaEntry(new() { Id = "a", Provider = "codex" },
            new() { Snapshot = new(null, now.AddMinutes(-1)) { AccountKey = "same" } });
        SyncState.QuotaPart remote = new("b", "codex", "", "same", null, [], SyncFailure.Network,
            SyncState.Snapshot.From(new(null, now) { Windows = [new("5h", Msg.Of("window.fiveHour"), 97, null, 18000)] }));
        var entries = new QuotaMerger("me", "PC", [new("them", "remote", null, "macos", "1", null, 0, null, new(null, [remote], []))],
            new Dictionary<string, SyncLink>(), new Dictionary<SyncMember, string>(), now).Entries([local], new Dictionary<string, List<string>>());
        var exported = StatusFile.Build("me", entries, UsageSummary.Empty, null, now).Sources.Single();
        Assert.Equal(3, exported.Windows.Single().Remaining);
        Assert.Equal(now.ToUnixTimeSeconds(), exported.ReadAt);
        Assert.Equal(SyncFailure.Network, exported.Error);
        // 远端胜出、错误也来自远端：读数和错误都标那台。
        Assert.False(exported.Machine!.Local);
    }

    [Fact] public void LocalSourcesCarryTheLocalMachine()
    {
        var machine = J(Export("codex", new(null, now))).Items("sources").Single().GetProperty("machine");
        Assert.Equal("windows-d1bc04", machine.GetProperty("id").GetString());
        Assert.True(machine.GetProperty("local").GetBoolean());
        // 没设别名的机器没有这个键。
        Assert.DoesNotContain("alias", machine.GetRawText());
    }

    [Fact] public void AliasesTravelBesideMachineIds()
    {
        // 远端胜出的卡：别名跟着机器号，设备名不进快照。
        var local = new QuotaEntry(new() { Id = "a", Provider = "codex" },
            new() { Snapshot = new(null, now.AddMinutes(-2)) { AccountKey = "same" } });
        SyncState.QuotaPart remote = new("b", "codex", "", "same", null, [], null,
            SyncState.Snapshot.From(new(null, now) { Windows = [new("5h", Msg.Of("window.fiveHour"), 97, null, 18000)] }));
        var entries = new QuotaMerger("me", "PC", [new("peer", "peer-PC", null, "macos", "1", null, 0, null, new(null, [remote], []))],
            new Dictionary<string, SyncLink>(), new Dictionary<SyncMember, string>(), now)
            .Entries([local], new Dictionary<string, List<string>>());
        var raw = JsonSerializer.Serialize(StatusFile.Build("me", entries, UsageSummary.Empty, null, now,
            machineAliases: new Dictionary<string, string> { ["me"] = "mf", ["peer"] = "书房 \"PC\"" }), StatusFile.Format);
        var machine = J(raw).Items("sources").Single().GetProperty("machine");
        Assert.Equal(("mac-531bf1", "书房 \"PC\""), (machine.GetProperty("id").GetString(), machine.GetProperty("alias").GetString()));
        Assert.False(machine.GetProperty("local").GetBoolean());
        Assert.DoesNotContain("peer-PC", raw);
    }

    /// 本机设备名称即 status.json 里的 alias，改名立即重写快照；不开同步时允许留空（省略 alias），重新开启同步时回退到非空默认名。
    [Fact] public void AliasesFollowDeviceNameAndRewriteTheFile() => SettingsWindowTests.OnWindowThread(async () =>
    {
        var data = Temp();
        Cache(data, "codex", new(null, now));
        using var state = new AppState(data) { WritesStatusFile = true };
        string Status() => File.ReadAllText(Path.Combine(data, "status.json"));

        // 规范化后立即写进快照。
        await state.Sync.Rename("  mf\t");
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        Assert.Equal("mf", state.Sync.DeviceName);
        Assert.Contains("\"alias\": \"mf\"", Status());
        // 不开同步时清空名称，status.json 省略 alias。
        await state.Sync.Rename("\t ");
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        Assert.Equal("", state.Sync.DeviceName);
        Assert.DoesNotContain("alias", Status());
        // 离开同步不丢空名状态；若再次开启同步，空名自动回退到非空计算机名。
        await DevicesUpdated(state, state.LeaveSync);
        Assert.Equal("", state.Sync.DeviceName);
    });

    /// 等设备列表的变化处理完：先通知一次，后台重新合计完用量再通知一次。不等的话用量库还开着，临时目录删不掉。
    static async Task DevicesUpdated(AppState state, Func<Task> change)
    {
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var count = 0;
        void OnChanged() { if (++count == 2) done.SetResult(); }
        state.Changed += OnChanged;
        try
        {
            await change();
            await done.Task.WaitAsync(TimeSpan.FromSeconds(10));
        }
        finally { state.Changed -= OnChanged; }
    }

    /// 同步设备列表尚未加载（启动读不到同步码）时改本机名，不得清空已有手动归卡；仍立即重写 status.json。
    [Fact] public void RenamingDeviceDoesNotClearQuotaGroupsWhenSyncStartupFails() => SettingsWindowTests.OnWindowThread(async () =>
    {
        var data = Temp();
        var known = new string('b', 32);
        var source = new QuotaSource { Id = "local-1", Provider = "deepseek" };
        File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(new
        {
            Quotas = new[] { source },
            StatusFile = true,
            StatusBalances = true,
            Language = "zh-CN",
            Sync = new { On = true },
            QuotaGroups = new Dictionary<string, string> { [$"{known} src-1"] = "claude acct" },
        }));
        File.WriteAllText(Path.Combine(data, "quota-cache.json"), JsonSerializer.Serialize(new Dictionary<string, QuotaState>
        {
            [source.Id] = new() { Snapshot = new(null, now) },
        }));
        using var state = new AppState(data);
        await DevicesUpdated(state, state.Sync.Resume); // 没存过同步码
        Assert.NotNull(state.Sync.Problem);
        Assert.False(state.Sync.HasLoadedDevices);

        await state.Sync.Rename("Studio PC");
        await Dispatcher.Yield(DispatcherPriority.ContextIdle);
        Assert.Contains("\"alias\": \"Studio PC\"", File.ReadAllText(Path.Combine(data, "status.json")));
        var saved = JsonSerializer.Deserialize<Settings>(File.ReadAllText(Path.Combine(data, "settings.json")))!;
        Assert.Equal("claude acct", saved.QuotaGroups[$"{known} src-1"]);

        // 设备列表加载完成后，即使 Puller 未创建且存在启动错误，直接调用 RemoveDevice 仍能移除设备并裁剪手动归卡。
        using (var store = new DeviceStore(Path.Combine(data, "devices.sqlite")))
        {
            var batch = new SyncBatch(store.NextPull(known));
            batch.Add(new("h", new(null, [], []), new("u", [], [], 0, false), new("h", [], [], 0, false)));
            store.Apply(batch, new(known, "Mac", "macos", "1", 0), 0, null, null, now, default);
        }
        await DevicesUpdated(state, () => state.Sync.Rename(known, "Mac mini"));
        Assert.True(state.Sync.HasLoadedDevices);
        Assert.NotNull(state.Sync.Problem);
        Assert.Single(state.Sync.Devices);
        Assert.Equal("claude acct", JsonSerializer.Deserialize<Settings>(File.ReadAllText(Path.Combine(data, "settings.json")))!.QuotaGroups[$"{known} src-1"]);

        await DevicesUpdated(state, () => state.RemoveDevice(state.Sync.Devices.Single()));
        Assert.Empty(state.Sync.Devices);
        Assert.True(state.Sync.Removed.ContainsKey(known));
        var pruned = JsonSerializer.Deserialize<Settings>(File.ReadAllText(Path.Combine(data, "settings.json")))!;
        Assert.Empty(pruned.QuotaGroups);
    });

    [Fact] public void NeverDeleteAnUnownedFile()
    {
        var data = Temp();
        var path = Path.Combine(data, "status.json");
        File.WriteAllText(path, "unrelated");
        using var state = new AppState(data);
        state.WritesStatusFile = false;
        Assert.True(File.Exists(path));
        Assert.Equal("unrelated", File.ReadAllText(path));
    }

    static string Export(string provider, ProviderSnapshot snapshot, bool allowed = true)
    {
        var source = new QuotaSource { Id = "private@Ubuntu/user", Provider = provider, Nickname = "private@example.invalid" };
        return JsonSerializer.Serialize(StatusFile.Build("me", [new(source, new() { Snapshot = snapshot })],
            UsageSummary.Empty, null, now, allowed), StatusFile.Format);
    }

    static void Cache(string data, string provider, ProviderSnapshot snapshot, bool legacy = false)
    {
        var source = new QuotaSource { Id = "private@Ubuntu/user", Provider = provider, Nickname = "private@example.invalid" };
        File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(new { Quotas = new[] { source }, StatusFile = legacy, Language = "zh-CN" }));
        File.WriteAllText(Path.Combine(data, "quota-cache.json"), JsonSerializer.Serialize(new Dictionary<string, QuotaState> { [source.Id] = new() { Snapshot = snapshot } }));
    }

    [SharedQuotaFact] public void DecimalAmountsSurviveParsingCacheAndEveryOutput()
    {
        foreach (var row in J(SharedQuotaFactAttribute.Load("amounts.json")).EnumerateArray())
        {
            var provider = row.Need("provider");
            var response = J(row.Need("response"));
            ProviderSnapshot Parse(DateTimeOffset at) => provider switch
            {
                "codex" => CodexProvider.Usage(response, at),
                "ollama" => KeyProviders.ReadOllama(response, at),
                "openrouter" => KeyProviders.ReadOpenRouterCredits(response, at),
                "deepseek" => KeyProviders.ReadDeepSeek(response, at),
                "mimo" => KeyProviders.ReadMiMoBalance(response, at),
                "commandcode" => KeyProviders.ReadCommandCode(response, J(row.Need("subscription")), at),
                _ => throw new ArgumentException(provider),
            };
            var snapshot = Parse(now);
            var loaded = JsonSerializer.Deserialize<ProviderSnapshot>(JsonSerializer.Serialize(snapshot))!;
            var file = Export(provider, loaded);
            Assert.DoesNotContain("private", file);
            var expected = row.Items("expected").Select(x => x.GetString()).ToList();
            var exit = (int)row.Int("exit")!;
            foreach (var mode in new string[][] { [], ["--text"], ["--json"] })
            {
                var (code, output) = QuotaCommandTests.Query(file, mode);
                Assert.Equal(exit, code);
                if (mode is ["--json"])
                {
                    var values = J(output).Items("subscriptions").Single().Items("balances").Select(a => a.GetProperty("value")).ToList();
                    Assert.Equal(expected, values.Select(v => v.GetRawText()));
                    if (provider is "ollama" or "openrouter" && values.Count == 2) Assert.True(values[1].GetDecimal() >= 0.07m);
                }
                else if (mode is ["--text"] && row.Str("amountText") is { } text) Assert.Contains(text, output);
                else if (row.Str("humanCredits") is { } human) Assert.Contains(human + " credits", output);
                else foreach (var value in expected) Assert.Contains(value + " ", output);
            }

            // 再用真时钟、临时设置和实际控制台进程走一次。CLI 没有改时钟的入口。
            var data = Temp();
            Cache(data, provider, Parse(DateTimeOffset.UtcNow));
            using var state = new AppState(data) { WritesStatusFile = true };
            var status = File.ReadAllText(Path.Combine(data, "status.json"));
            Assert.DoesNotContain("private", status);
            foreach (var mode in new[] { "", "--text", "--json" })
            {
                var (code, output, error) = RunCli(data, $"quota {mode}");
                Assert.Equal("", error);
                Assert.Equal(exit, code);
                Assert.DoesNotContain("private", output);
                Assert.DoesNotContain('\x1b', output);
                if (mode == "--json") Assert.Equal(expected, J(output).Items("subscriptions").Single().Items("balances").Select(a => a.GetProperty("value").GetRawText()));
                else if (mode == "--text" && row.Str("amountText") is { } text) Assert.Contains(text, output);
                else if (row.Str("humanCredits") is { } human) Assert.Contains(human + " credits", output);
                else foreach (var value in expected) Assert.Contains(value + " ", output);
            }
        }
    }

    internal static (int Code, string Output, string Error) RunCli(string directory, string arguments)
    {
        var config = new DirectoryInfo(AppContext.BaseDirectory).Parent!.Name;
        var exe = Path.Combine(Repository(), "windows", "PulseBar.Cli", "bin", config, "net10.0", "pulsebar.exe");
        var start = new System.Diagnostics.ProcessStartInfo(exe, arguments)
        {
            CreateNoWindow = true, UseShellExecute = false, RedirectStandardError = true, RedirectStandardOutput = true,
            WorkingDirectory = directory, Environment = { ["PULSEBAR_SUPPORT_DIR"] = directory },
        };
        using var process = System.Diagnostics.Process.Start(start)!;
        var stdout = process.StandardOutput.ReadToEnd();
        var stderr = process.StandardError.ReadToEnd();
        process.WaitForExit();
        return (process.ExitCode, stdout, stderr);
    }

    [Fact] public void ProcessSeparatesErrorsAndOutput()
    {
        var data = Temp();
        var path = Path.Combine(data, "status.json");
        void Check(int expected, string arguments)
        {
            var (code, stdout, stderr) = RunCli(data, arguments);
            Assert.Equal(expected, code);
            Assert.Equal("", code < 2 ? stderr : stdout);
            if (code >= 2) Assert.Single(stderr.Split('\n', StringSplitOptions.RemoveEmptyEntries));
            else Assert.EndsWith("\n", stdout);
        }
        foreach (var args in new[] { "--help", "--version", "quota --help" }) Check(0, args);
        Check(2, "quota --text --json");
        Check(3, "quota");
        File.WriteAllText(path, "{");
        Check(4, "quota --json");
        using (File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None)) Check(3, "quota --json");
        File.WriteAllText(path, Export("codex", new(null, now)));
        Check(5, "quota claude");
        Check(1, "quota");
    }

    [SharedQuotaFact] public void OllamaCacheAndConsentAreIndependent()
    {
        var fresh = KeyProviders.ReadOllama(J(SharedQuotaFactAttribute.Load("ollama.json")), now);
        var old = fresh with { QuotaBalances = [] };
        Assert.DoesNotContain("balances", Export("ollama", old, false));
        var legacy = QuotaCommandTests.Query(Export("ollama", old), "--text");
        Assert.Equal(1, legacy.Code);
        Assert.Contains("partial=included", legacy.Output);
        Assert.Contains("topped_up=3.25 USD", legacy.Output);
        Assert.DoesNotContain(" included=", legacy.Output);
        var full = QuotaCommandTests.Query(Export("ollama", fresh), "--text");
        Assert.Equal(0, full.Code);
        Assert.Contains("included=12.5 USD", full.Output);
        Assert.Contains("topped_up=3.25 USD", full.Output);
        var data = Temp();
        var path = Path.Combine(data, "status.json");
        Cache(data, "ollama", fresh, true);
        using (var state = new AppState(data))
        {
            state.WritesStatusFile = true; // 重复赋值不等于再次授权
            Assert.False(state.ExportsBalances);
            Assert.DoesNotContain("balances", File.ReadAllText(path));
            state.WritesStatusFile = false;
            Assert.False(File.Exists(path));
            state.WritesStatusFile = true;
            Assert.Contains("balances", File.ReadAllText(path));
        }
        using var reopened = new AppState(data);
        Assert.True(reopened.ExportsBalances);
        reopened.WritesStatusFile = false;
        Assert.False(File.Exists(path));
    }

    [Fact] public void CleanupRetriesOnlyTheOwnedUnchangedFile()
    {
        foreach (var change in new[] { "none", "edit", "replace" })
        {
            var data = Temp();
            var path = Path.Combine(data, "status.json");
            using (var state = new AppState(data) { WritesStatusFile = true })
            using (File.OpenRead(path))
            {
                state.WritesStatusFile = false;
                Assert.Equal("settings.statusFile.retry", state.StatusFileError?.Key);
                Assert.True(File.Exists(path));
            }
            if (change == "edit") File.AppendAllText(path, " ");
            if (change == "replace")
            {
                File.Copy(path, path + ".other");
                File.SetLastWriteTimeUtc(path + ".other", File.GetLastWriteTimeUtc(path));
                File.Move(path + ".other", path, true);
            }
            using var reopened = new AppState(data);
            Assert.False(reopened.WritesStatusFile);
            Assert.Equal(change != "none", File.Exists(path));
            Assert.Equal(change == "none" ? null : "settings.statusFile.unverified", reopened.StatusFileError?.Key);
        }
    }

    [Fact] public void LegacyFirstWriteDeniedThenRevoked()
    {
        var data = Temp();
        var path = Path.Combine(data, "status.json");
        File.WriteAllText(path, "unverified legacy file");
        File.WriteAllText(Path.Combine(data, "settings.json"), """{"StatusFile":true}""");
        using var state = new AppState(data);
        using (File.OpenRead(path))
        {
            state.UpdateStatusFile();
            Assert.Equal("settings.statusFile.failed", state.StatusFileError?.Key);
            state.WritesStatusFile = false;
            Assert.Equal("settings.statusFile.unverified", state.StatusFileError?.Key);
        }
        state.UpdateStatusFile();
        Assert.Equal("settings.statusFile.unverified", state.StatusFileError?.Key);
        Assert.Equal("unverified legacy file", File.ReadAllText(path));
        File.Delete(path);
        state.UpdateStatusFile();
        Assert.Null(state.StatusFileError);
    }

    [Theory]
    [InlineData(259200, "ok", true)]
    [InlineData(null, "unknown", true)]
    [InlineData(0, "stale", false)]
    [InlineData(-1, "stale", false)]
    public void QoderPlanHistoryAndExpiry(int? seconds, string status, bool recorded)
    {
        var path = Path.Combine(Temp(), "history.sqlite");
        var before = now.AddMinutes(-10);
        var expiry = seconds is int n ? now.AddSeconds(n) : (DateTimeOffset?)null;
        ProviderSnapshot Read(DateTimeOffset at, int remaining, DateTimeOffset? end)
        {
            var usage = new { userId = "u-1", userType = "pro", expiresAt = end?.ToUnixTimeMilliseconds(),
                userQuota = new { total = 2000, used = 2000 - remaining, remaining } };
            return QoderProvider.Read(JsonSerializer.SerializeToElement(new { response = new { response = new { usage } } }), at).Snapshot;
        }

        // 升级前的 plan 窗口不带到期日。同一来源的下一次有效读数应接在原周期后面。
        using (var history = new QuotaHistory(path)) history.Record("q", "qoder", Read(before, 1500, null), before);
        var fresh = Read(now, 500, expiry);
        using (var history = new QuotaHistory(path)) history.Record("q", "qoder", fresh, now);
        using var check = new QuotaHistory(path);
        var cycle = check.Overview("q", fresh.Windows, now).Cycles.Single().Cycles.Single();
        Assert.Equal((before, recorded ? now : before, recorded ? 75d : 25d, recorded ? 2 : 1),
            (cycle.FirstSeen, cycle.LastSeen, cycle.Total, cycle.Samples));
        Assert.Null(cycle.CycleReset);
        Assert.Equal(recorded ? new[] { 25d, 75d } : [25d], check.Load("q", now)["plan"].Select(s => s.Value));

        var cached = JsonSerializer.Deserialize<ProviderSnapshot>(JsonSerializer.Serialize(fresh))!;
        var (code, output) = QuotaCommandTests.Query(Export("qoder", cached), "qoder", "--json");
        Assert.Equal(status == "ok" ? 0 : 1, code);
        var subscription = J(output).Items("subscriptions").Single();
        var window = subscription.Items("windows").Single();
        var balance = subscription.Items("balances").Single();
        foreach (var item in new[] { window, balance })
        {
            Assert.Equal(status, item.Str("status"));
            Assert.Equal(JsonValueKind.Null, item.GetProperty("resetsAt").ValueKind);
            Assert.Equal(expiry, item.GetProperty("expiresAt").Deserialize<DateTimeOffset?>());
        }
        Assert.Equal(status == "ok" ? 25 : (int?)null, window.Int("remainingPercent"));
        Assert.Equal(status == "ok" ? 500m : (decimal?)null, balance.DecimalValue("value"));
    }

    [Fact] public void DeepSeekKeepsKnownPartsWithoutCountingThemTwice()
    {
        var snapshot = KeyProviders.ReadDeepSeek(J("""
            {"balance_infos":[
              {"currency":"USD","total_balance":"12.50","topped_up_balance":"10.00"},
              {"currency":"CNY","total_balance":"0","topped_up_balance":"0","granted_balance":"0"}]}
            """), now);
        var text = QuotaCommandTests.Query(Export("deepseek", snapshot), "--text");
        Assert.Equal((0, "deepseek-1 total=0 CNY topped_up=0 CNY granted=0 CNY total=12.5 USD topped_up=10 USD age=0s machine=local"), text);
        Assert.Equal(["CNY:topped_up", "CNY:granted", "USD:total"], snapshot.Amounts.Select(a => $"{a.Currency}:{a.Kind}"));
        Assert.DoesNotContain("balances", Export("deepseek", snapshot, false));

        // 旧缓存里记账用的分项和显示文字都不能用来补导出字段。
        var old = snapshot with { QuotaBalances = [new("total", "USD", 12.50m)] };
        Assert.Equal("deepseek-1 total=12.5 USD age=0s machine=local", QuotaCommandTests.Query(Export("deepseek", old), "--text").Output);
    }

    [Theory]
    [InlineData(false, false, 5, 0)]
    [InlineData(true, true, 5, 0)]
    [InlineData(true, false, null, 0)]
    public void CodexCreditsRequireAnExplicitAmount(bool hasCredits, bool unlimited, int? balance, int exit)
    {
        var response = JsonSerializer.SerializeToElement(new
        {
            rate_limit = new { primary_window = new { used_percent = 93 } },
            credits = new { has_credits = hasCredits, unlimited, balance },
        });
        var snapshot = CodexProvider.Usage(response, now);
        var text = QuotaCommandTests.Query(Export("codex", snapshot), "--text");
        Assert.Equal(exit, text.Code);
        Assert.DoesNotContain("credits=", text.Output);
    }

    [Fact] public void CreditsAndMeasuredZeroComeFromTheResponse()
    {
        var codex = CodexProvider.Usage(J("""{"plan_type":"free","credits":{"has_credits":true,"balance":"127.501"}}""")) with { FetchedAt = now };
        Assert.Contains("credits=127.5 age=", QuotaCommandTests.Query(Export("codex", codex), "--text").Output);
        Assert.Contains("\"value\":127.501,", QuotaCommandTests.Query(Export("codex", codex), "--json").Output);
        var plan = QoderProvider.Read(J("""
            {"response":{"response":{"usage":{"expiresAt":1799999999000,"userQuota":{"total":1000,"remaining":300}}}}}
            """), now).Snapshot;
        var expired = QuotaCommandTests.Query(Export("qoder", plan), "--text");
        Assert.Contains("plan=stale expired", expired.Output);
        Assert.Contains("included=stale credits expired", expired.Output);

        foreach (var total in new[] { 0, 100 })
        {
            var mimo = KeyProviders.ReadMiMoPlan(J($$"""
                {"period":{"start_at":"2027-01-01 00:00:00","end_at":"2027-02-01 00:00:00"},"quota":{"total_credits":{{total}},"used_credits":{{total}}},"plan_code":"p","auto_renew":true}
                """), now);
            var report = QuotaCommandTests.Query(Export("mimo", mimo), "--text");
            Assert.Contains(total == 0 ? "plan=unknown" : "left plan=0%", report.Output);
        }
    }

    [Fact] public void NeverParseDisplayTextOrExportPoolNames()
    {
        var snapshot = new ProviderSnapshot("private", now)
        {
            Windows = [new("private@example.com", QuotaWindow.LabelFor(18000, "private@example.com"), 33, null, 18000),
                new("private-raw", Msg.Of("window.private"), 10, null, null)],
            Balances = [new("private", "$99.00", "secret")], Resets = [new("private", 12, null, null)],
            Notes = [Msg.Quoted("private note")], Account = "private@example.com",
        };
        var file = Export("codex", snapshot);
        foreach (var key in new[] { "private", "secret", "99.00", "balances" }) Assert.DoesNotContain(key, file);
        Assert.Contains("partial=note left 5h=67%", QuotaCommandTests.Query(file, "--text").Output);
    }

    [Fact] public void MiniMaxPreservesPoolIdentityWithoutExportingModelNames()
    {
        var snapshot = KeyProviders.ReadMiniMax(J("""
            {"model_remains":[
              {"model_name":"private-a","current_interval_remaining_percent":83,"current_weekly_remaining_percent":37},
              {"model_name":"private-b","current_interval_remaining_percent":61,"current_weekly_remaining_percent":19},
              {"model_name":"MiniMax-M2.5","current_weekly_remaining_percent":50}]}
            """), now);
        var file = Export("minimax", snapshot);
        Assert.DoesNotContain("private", file);
        Assert.Contains("pool1-5h=83% pool1-week=37% pool2-5h=61% pool2-week=19% m2.5-week=50%",
            QuotaCommandTests.Query(file, "--text").Output);
    }

    [Fact] public void PartialExplainsOnlyTheFirstKnownOmission()
    {
        var s = CodexProvider.Usage(J("""
            {"rate_limit":{"primary_window":{"used_percent":23}},"credits":{"has_credits":true,"balance":"753.82"}}
            """), now);
        var restricted = Export("codex", s, false);
        Assert.DoesNotContain("753.82", restricted);
        Assert.DoesNotContain("balances", restricted);
        Assert.Equal((1, "codex-1 partial=amount_scope left 5h=77% age=0s machine=local"), QuotaCommandTests.Query(restricted, "--text"));
        Assert.Equal((0, "codex-1 left 5h=77% credits=753.82 age=0s machine=local"), QuotaCommandTests.Query(Export("codex", s), "--text"));
        string? Reason(ProviderSnapshot snapshot, bool allow = true) =>
            J(Export("codex", snapshot, allow)).Items("sources").Single().Str("partialReason");
        var withNote = s with { Notes = [Msg.Of("provider.credit.expiryUnreadable", ("reason", "private"))] };
        Assert.Equal("amount_scope", Reason(withNote, false));
        Assert.Equal("reset_expiry", Reason(withNote));
        Assert.Equal("display", Reason(s with { QuotaBalances = [] }));
        Assert.Equal("amount", Reason(s with { QuotaBalances = [new("total", "private", 5)] }));
    }

    [Fact] public void FailedCleanupNeverRemovesAReplacementOnRetry()
    {
        var data = Temp();
        var path = Path.Combine(data, "status.json");
        using var state = new AppState(data) { WritesStatusFile = true };
        using (File.OpenRead(path)) state.WritesStatusFile = false;
        File.Move(path, path + ".original");
        File.WriteAllText(path, "other");
        state.UpdateStatusFile();
        Assert.Equal("settings.statusFile.unverified", state.StatusFileError?.Key);
        Assert.Equal("other", File.ReadAllText(path));
        state.UpdateStatusFile();
        Assert.Equal("other", File.ReadAllText(path));
    }
}
