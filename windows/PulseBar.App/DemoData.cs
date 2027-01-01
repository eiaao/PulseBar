namespace PulseBar;

static class DemoData
{
    static readonly UsageSource claude = new("claude", LogKind.Claude, "Claude Code", "claude", ""), codex = new("codex", LogKind.Codex, "Codex", "codex", ""), opencode = new("opencode", LogKind.OpenCode, "OpenCode", "opencode", ""), wsl = claude with { Id = "wsl", Name = "Claude Code · WSL" };
    public static List<UsageSource> Sources() => [claude, codex, opencode, wsl];
    /// 其余的内置工具没有记录。
    public static Dictionary<string, SourceStatus> Status() => new() { ["claude"] = Read(412, 3), ["codex"] = Read(96, 40), ["opencode"] = Read(1, 26 * 60) };
    static SourceStatus Read(int logs, int minutes) => new(logs, 0, 0, null, DateTimeOffset.Now.AddMinutes(-minutes));

    public static List<QuotaEntry> Entries()
    {
        var now = DateTimeOffset.Now;
        QuotaWindow W(string id, string? name, double remaining, double hoursLeft, double hours) => new(id, QuotaWindow.LabelFor(hours * 3600, name is null ? null : Msg.Quoted(name)), 100 - remaining, now.AddHours(hoursLeft + 0.01), hours * 3600);
        QuotaEntry E(string id, string? plan, List<QuotaWindow> windows, List<ResetCredit>? resets = null, List<Balance>? balances = null) =>
            new(new() { Id = id, Provider = id, UsageSources = id is "claude" or "codex" ? [id] : null }, new() { Snapshot = new(plan, now) { AccountKey = id,  Windows = windows, Resets = resets ?? [], Balances = balances ?? [] } });
        // 阶跃的额度桶：不重置，只会到期。
        QuotaWindow Bucket(string id, Msg label, double remaining, int days) => new(id, label, 100 - remaining, null, null) { ExpiresAt = now.AddDays(days).AddHours(3) };
        Balance Credits(Msg label, string left, string total, int days) => new(label, left, Msg.Of("provider.stepfun.totalAndExpiry", ("total", total), ("date", now.AddDays(days).AddHours(3).ToOffset(TimeSpan.FromHours(8)).ToString("yyyy-MM-dd HH:mm"))));
        return
        [
            E("claude", "MAX",
                [W("5h", null, 36, 1.39, 5), W("weekly", null, 12, 28, 168), new("model:fable", Msg.Of("window.model.weekly", ("name", "Fable")), 71, now.AddHours(28), 7 * 86400)],
                [new("Limit Reset", 2, now.AddHours(18 * 24 + 23.5), Msg.Of("provider.credit.refillsBoth")), new("Fable Reset", 1, now.AddHours(5 * 24 + 23.5), Msg.Of("provider.credit.refillsFable"))]),
            E("antigravity", null, [W("gemini-5h", "Gemini", 72, 3, 5), W("gemini-weekly", "Gemini", 46, 64, 168), W("3p-5h", "Claude", 83, 3, 5), W("3p-weekly", "Claude", 61, 80, 168)]),
            E("codex", "PRO", [W("primary", null, 59, 2.59, 5), W("secondary", null, 67, 103, 168)]),
            E("kimi", null, [W("limit-18000", null, 78, 3.89, 5), W("plan", null, 69, 122, 168)]),
            E("glm", "PRO", [W("5h", null, 91, 4.19, 5), W("weekly", null, 74, 115, 168)]),
            E("minimax", null, [W("MiniMax-M3-5h", "MiniMax-M3", 94, 4.39, 5), W("MiniMax-M3-weekly", "MiniMax-M3", 82, 134, 168)]),
            E("grokbot", null, [W("monthly", null, 88, 300, 720)]),
            E("ollama", null, [W("monthly", null, 72.5, 300, 720)], balances: [new(Msg.Of("provider.ollama.included"), "$72.50", Msg.Of("provider.ollama.allowance", ("amount", "$100.00"))), new(Msg.Of("provider.ollama.purchased"), "$25.00", null)]),
            E("copilot", null, [W("premium_interactions-P1M", "AI Credits", 38, 300, 720)], balances: [new(Msg.Of("provider.copilot.used", ("name", Msg.Quoted("AI Credits"))), "930 / 1,500", null), new(Msg.Of("window.scoped.monthly", ("name", Msg.Of("provider.copilot.chat"))), Msg.Of("provider.codex.creditsUnlimited"), null)]),
            E("factory", null, [.. new[] { ("standard", Msg.Of("provider.factory.standardPool"), 64.0), ("core", Msg.Quoted("Droid Core"), 92.0) }.SelectMany(p => new QuotaWindow[] {
                new(p.Item1 + "-5h", QuotaWindow.LabelFor(5 * 3600, p.Item2), 100 - p.Item3, now.AddHours(2.4), 5 * 3600), new(p.Item1 + "-weekly", QuotaWindow.LabelFor(7 * 86400, p.Item2), 104 - p.Item3, now.AddHours(70), 7 * 86400),
                new(p.Item1 + "-monthly", QuotaWindow.LabelFor(30 * 86400, p.Item2), 110 - p.Item3, now.AddHours(400), 30 * 86400) })], balances: [new(Msg.Of("provider.factory.extraUsage"), "$12.34", null)]),
            E("stepfun", "Token-Plus", [Bucket("addon", Msg.Of("provider.stepfun.otherBucket", ("type", "addon")), 12.5, 6), Bucket("subscription", Msg.Of("window.plan"), 61.4, 19)], balances: [Credits(Msg.Of("provider.stepfun.otherBucket", ("type", "addon")), "50M", "400M", 6), Credits(Msg.Of("window.plan"), "983M", "1,600M", 19)]),
            E("bailian", null, [W("Coding Plan-5h", "Coding Plan", 62, 2.2, 5), W("Coding Plan-weekly", "Coding Plan", 75, 90, 168), W("Token Plan-per5Hour", "Token Plan", 57, 3.1, 5), W("Token Plan-per1Week", "Token Plan", 87, 120, 168)]),
            E("grokcli", "SuperGrok", [W("credits", null, 62.5, 80, 168)], balances: [new(Msg.Of("provider.xai.prepaid"), "$12.50", null), new(Msg.Of("provider.grokcli.onDemand"), "$3.20 / $50.00", null)]),
            E("qoder", null, [new("plan", Msg.Of("window.plan"), 25, null, null) { ExpiresAt = now.AddDays(12) }, new("organization", Msg.Of("provider.qoder.organization"), 85.7, null, null)], balances: [.. new[] { (Msg.Of("window.plan"), "500 / 2,000"), (Msg.Of("provider.qoder.organization"), "300 / 350"), (Msg.Of("provider.qoder.addOn"), "1.5 / 1,000") }.Select(b => new Balance(Msg.Of("provider.copilot.used", ("name", b.Item1)), b.Item2 + " Credits", null))]),
            E("muse", "Muse Code Max Usage", [W("5h", null, 82.75, 2.7, 5), W("weekly", null, 41, 60, 168)]),
            E("xai", null, [], balances: [new(Msg.Of("provider.xai.prepaid"), "$38.20", Msg.Of("provider.xai.booked", ("booked", "$50.00"), ("used", "$11.80")))]),
            E("openaiapi", null, [], balances: [new(Msg.Of("provider.spending.month", ("year", now.UtcDateTime.Year), ("month", now.UtcDateTime.Month)), "$128.40", Msg.Of("provider.spending.utcMonth"))]),
            E("moonshot", null, [], balances: [new(Msg.Of("provider.mimo.available"), "¥46.59", Msg.Of("provider.moonshot.cashAndVoucher", ("cash", "-¥3.00"), ("voucher", "¥46.59")))]),
            E("mimo", null, [], balances: [new(Msg.Of("provider.mimo.available"), "¥95.50", Msg.Of("provider.mimo.cashAndGift", ("cash", "¥90.00"), ("gift", "¥5.50")))]),
            E("deepseek", null, [], balances: [new(Msg.Of("provider.deepseek.balance"), "¥86.40", Msg.Of("provider.deepseek.toppedUp", ("amount", "¥86.40")))]),
        ];
    }

    static readonly string mac = new('b', 32), old = new('c', 32);
    public static Dictionary<string, SyncLink> Links => new() { [mac] = new(SyncLinkState.Online) };

    /// 另外两台电脑：一台在线，一台离线三小时。
    public static List<SyncDevice> Devices()
    {
        var now = DateTimeOffset.Now;
        SyncState.QuotaPart Part(string provider, string? account, string? title, DateTimeOffset at, params (string Id, string Key, double Used, double HoursLeft, double Hours)[] windows) => new(provider, provider, "", account, title, provider == "claude" ? ["claude"] : [], null,
            new(at.ToUnixTimeMilliseconds(), "PRO", [.. windows.Select(w => new SyncState.Window(w.Id, Msg.Of(w.Key), w.Used, now.AddHours(w.HoursLeft).ToUnixTimeMilliseconds(), w.Hours * 3600))], [], null, [], []));
        SyncState State(params SyncState.QuotaPart[] parts) => new(now.ToUnixTimeMilliseconds(), [.. parts], [new("claude", "claude", "Claude Code", "claude", true, true, false, now.ToUnixTimeMilliseconds())]);
        return
        [
            new(mac, "MacBook Pro", null, "macos", "1", now, 0, null, State(Part("claude", "claude", null, now.AddMinutes(-3), ("weekly", "window.weekly", 80, 28, 168)),
                Part("deepseek", "deepseek", null, now.AddMinutes(-9)) with { Snapshot = new(now.AddMinutes(-9).ToUnixTimeMilliseconds(), null, [], [], null, [new(Msg.Of("provider.deepseek.balance"), "¥86.40", null)], []) },
                Part("codex", "other", null, now, ("primary", "window.fiveHour", 22, 3, 5), ("secondary", "window.weekly", 35, 90, 168)))),
            new(old, "书房里那台很久没有打开的旧电脑", null, "windows", "1", now.AddHours(-3), 400, null, State(Part("kimi", "kimi-old", null, now.AddHours(-3), ("limit-18000", "window.fiveHour", 95, 1, 5), ("plan", "window.weekly", 91, 60, 168)),
                Part("glm", "expired", null, now.AddHours(-3), ("5h", "window.fiveHour", 60, -1, 5)))),
        ];
    }

    static readonly Dictionary<string, QuotaDetails> details = [];

    /// 造一段记录走真正的入库和推算，图和数字才前后一致。
    public static QuotaDetails Details(QuotaEntry entry)
    {
        if (details.TryGetValue(entry.Source.Id, out var known)) return known;
        var (source, now, random) = (entry.Source, DateTimeOffset.Now, new Random(11));
        var path = System.IO.Path.Combine(System.IO.Path.GetTempPath(), $"pulsebar-demo-{Guid.NewGuid():N}.sqlite");
        var windows = entry.State.Snapshot!.Windows.Where(w => w.ResetsAt is not null).ToList();
        QuotaDetails d;
        using (var history = new QuotaHistory(path))
        {
            var used = windows.Select(_ => 0.0).ToArray();
            var ends = windows.Select(w => { var at = w.ResetsAt!.Value; while (at.AddSeconds(-w.DurationSeconds!.Value) > now.AddDays(-24)) at = at.AddSeconds(-w.DurationSeconds.Value); return at; }).ToArray();
            var money = 180.0;
            for (var at = now.AddDays(-24); at <= now; at = at.AddMinutes(25))
            {
                for (var i = 0; i < windows.Count; i++)
                {
                    if (at >= ends[i]) (ends[i], used[i]) = (ends[i].AddSeconds(windows[i].DurationSeconds!.Value), 0);
                    // 最后一个周期正好走到现在显示的数值。
                    var final = ends[i] >= windows[i].ResetsAt!.Value.AddMinutes(-1);
                    var steps = (final ? now - ends[i].AddSeconds(-windows[i].DurationSeconds!.Value) : TimeSpan.FromSeconds(windows[i].DurationSeconds!.Value)).TotalMinutes / 25;
                    var target = final ? windows[i].UsedPercent : 45 + 15 * (ends[i].Day % 4);
                    if (at.Wall().Hour is >= 9 or < 1) used[i] = Math.Min(final ? windows[i].UsedPercent : 100, used[i] + target / Math.Max(1, steps) * (0.4 + 1.9 * random.NextDouble()));
                    if (at.AddMinutes(25) > now) used[i] = windows[i].UsedPercent;
                }
                if (at.Wall().Hour is >= 9 and < 23) money -= random.NextDouble() * 0.23;
                if (at.AddMinutes(25) > now) money = Math.Min(money, 86.4);
                history.Record(source.Id, source.Provider, new(null, at) { Windows = [.. windows.Select((w, i) => w with { UsedPercent = used[i], ResetsAt = ends[i] })], Amounts = entry.IsBalance ? [new(source.Provider == "xai" ? "USD" : "CNY", "topped_up", money)] : [] }, at);
            }
            var (cycles, brief) = history.Overview(source.Id, windows, now);
            d = new() { Days = QuotaTrend.DayStarts(now, Clock.Zone), Cycles = cycles, Short = brief };
            d.Fill(history.Load(source.Id, now), now, Clock.Zone, now);
        }
        foreach (var suffix in new[] { "", "-wal", "-shm" }) System.IO.File.Delete(path + suffix);
        if (!entry.IsRemote && UsageLink.Resolve([source], Sources()).GetValueOrDefault(source.Id) is { Count: > 0 } links)
        {
            var usage = Usage(false);
            // 用量页里没有这两家的模型，用 GLM 的记录换个名字。
            if (source.Provider switch { "kimi" => "k3.1-pro", "deepseek" => "deepseek-v4.1-pro", _ => null } is { } model)
                usage = new(usage.AllDays, usage.AllCells.Where(c => c.Key.Model == "glm-5.4").ToDictionary(c => c.Key with { Model = model, Channel = c.Key.Source.Kind == LogKind.OpenCode ? source.Provider : null }, c => c.Value), []);
            foreach (var id in windows.Select(w => (string?)w.Id).Append(null))
                if (usage.Daily(links.ToHashSet(), item => UsageChannel.Share(item, source.Provider, id).Counts()) is { Count: > 0 } daily) d.Usage[id ?? ""] = daily;
            var recent = usage.AllCells.Where(c => links.Contains(c.Key.Source.Id) && UsageChannel.Share(c.Key.Item, source.Provider, null).Counts()).ToDictionary();
            // 18 周以前的：同样的来源，另加几个已经不用的老型号。
            string[] old = source.Provider == "claude" ? ["claude-opus-5-5", "claude-sonnet-5-5", "claude-opus-5", "claude-fable-5-2", "claude-haiku-4-5"] : [];
            var earlier = recent.Where(c => c.Key.Day < 30).ToDictionary(c => c.Key with { Day = c.Key.Day - 200 }, c => c.Value);
            foreach (var (name, i) in old.Select((name, i) => (name, i))) earlier[new(-200, claude, name)] = recent.Values.First().DividedBy(0.05 * (i + 1));
            d.Linked = new(usage.AllDays, recent, earlier, recent.Count == 0 ? null : usage.Today!.Value.AddDays(-208), item => UsageChannel.Share(item, source.Provider, null));
            foreach (var (id, trend) in d.Windows)
                if (trend.Span is not { Gain: > 5 }) continue;
                // 之前每 1% 是 $5，最近是 $4.1，少了 18%。
                else if (source.Provider == "claude") d.Estimate(id, [.. Enumerable.Range(0, 40).Select(i => new UsageTotals(120_000, 38_000, 5_600_000, 70_000, 4.1, 0).DividedBy(i < 30 ? 0.82 : 1))]);
                else d.PerPoint[id] = new(120_000, 38_000, 5_600_000, 70_000, 4.1, 0);
            foreach (var round in d.Short.SelectMany(s => s.Rounds)) d.Rounds[round.Id] = new((long)(round.Total * 6e4), (long)(round.Total * 2e4), (long)(round.Total * 2.6e6), 0, round.Total * 1.7, 0);
        }
        if (entry.Merged is { Devices: { Count: > 1 } devices })
            (d.Shares, d.WaitingFor) = (devices.Select((x, i) => (x.Id, Tokens: 4_200_000_000L / (i + 1))).ToDictionary(x => x.Id, x => x.Tokens), [devices[^1].Title]);
        return details[source.Id] = d;
    }

    /// 从 18 周的演示用量里取出选的那几天；更早的没有。
    public static UsageSummary Period(UsageSummary usage, UsagePeriod.Range range)
    {
        int Day(int index) => Array.IndexOf(range.Days, usage.AllDays[index]);
        return new(range.Days, usage.AllCells.Where(c => Day(c.Key.Day) >= 0).ToDictionary(c => c.Key with { Day = Day(c.Key.Day) }, c => c.Value),
            usage.AllProjectCells.Where(c => Day(c.Key.Day) >= 0).ToDictionary(c => c.Key with { Day = Day(c.Key.Day) }, c => c.Value));
    }

    /// 各项目加起来是总计，几台电脑加起来也是；`project` 为空表示全部项目。
    public static UsageSummary Usage(bool shared, string me = "", UsageMerge.Scope? scope = null, UsageProject? only = null)
    {
        var random = new Random(7);
        var days = Enumerable.Range(0, UsageSummary.DayCount).Select(i => Clock.Today.AddDays(i - UsageSummary.DayCount + 1)).ToArray();
        (UsageSource Source, string Model, double Share)[] models = [(claude, "claude-opus-5-6", 1), (claude, "claude-sonnet-5-6", 0.35), (claude, "claude-haiku-5-5", 0.12), (codex, "gpt-6.2-astra", 0.5), (codex, "gpt-6.1-terra", 0.4), (opencode, "glm-5.4", 0.3), (wsl, "glm-5.4", 0.25)];
        Dictionary<UsageSummary.CellKey, UsageTotals> cells = [];
        // 演示项目：两个重名的 web、一个主目录下的，没有写目录的，有别的电脑时再加上它们的。各项目加起来就是总计。
        List<(UsageProject Project, double Share)> projects = [(UsageProject.Folder(@"D:\work\shop\web"), 0.4), (UsageProject.Folder(@"D:\work\blog\web"), 0.25), (UsageProject.Folder(@"D:\work\api"), shared ? 0.1 : 0.25), (UsageProject.Unknown, 0.1)];
        if (shared) projects.Add((UsageProject.Remote, 0.15));
        // “其他电脑”那一份由另外几台平分，其余都是本机的。
        if (scope?.Device is { } device) projects = device == me ? projects.FindAll(p => !p.Project.IsRemote) : [(UsageProject.Remote, 0.15 / Devices().Count)];
        Dictionary<UsageSummary.ProjectKey, UsageTotals> projectCells = [];
        for (var d = 0; d < days.Length; d++)
        {
            var busy = random.NextDouble() < 0.06 ? 0 : (0.25 + 0.75 * d / days.Length) * (days[d].DayOfWeek is DayOfWeek.Sunday or DayOfWeek.Saturday ? 0.3 : 0.5 + random.NextDouble());
            foreach (var (source, model, share) in models)
            {
                UsageSummary.CellKey key = new(d, source, model, source == opencode ? "glm" : null);
                foreach (var (project, part) in projects)
                {
                    var k = busy * share * part * 1e6;
                    if (k <= 0) continue;
                    var totals = UsagePricing.Totals(new("", 0, "", null, model, null, (long)(5.2 * k), (long)(1.6 * k), null, (long)(250 * k), (long)(3.2 * k), 0, GenerationMs: source == opencode ? (long)(1.6 * k / 0.062) : null));
                    if (only is null || only.Equals(project)) cells[key] = cells.GetValueOrDefault(key) + totals;
                    if (d >= days.Length - UsageSummary.ProjectDays) projectCells[new(d, project)] = projectCells.GetValueOrDefault(new(d, project)) + totals;
                }
            }
        }
        var now = DateTimeOffset.Now;
        var rates = new UsageRates(now, Clock.Zone);
        // 速率也只算选中的那一份；另用一组随机数，总的图不变。
        var pick = new Random(11);
        var shares = only is null ? projects : projects.FindAll(p => only.Equals(p.Project));
        var chosen = shares.Sum(p => p.Share);
        for (var minute = 0; minute < 24 * 60; minute++)
            if (now.AddMinutes(-minute).Wall().Hour is >= 8 or < 1 && random.NextDouble() < 0.75)
                for (var n = random.Next(1, 7); n > 0; n--)
                {
                    var (source, model, _) = models[random.Next(models.Length)];
                    if (pick.NextDouble() < chosen) rates.Add(new("", now.AddMinutes(-minute).ToUnixTimeMilliseconds(), "", null, model, null, 6000, 3000, null, 240000, 0, 0), source);
                }
        return new(days, cells, projectCells, rates, DayContext.Of(now, Clock.Zone));
    }
}
