using System.Text.Json;
using static PulseBar.QuotaAlerts;
using static PulseBar.TestTools;

namespace PulseBar;

/// 和 macOS 版的 QuotaAlertTests 逐项对应。
public sealed class QuotaAlertTests : ChineseTests
{
    const double Week = 7 * 86400;
    static readonly DateTimeOffset start = Iso("2026-12-20T14:00:00Z")!.Value; // 周日
    /// 本周期还剩这么多时间的时刻。
    static DateTimeOffset Left(double percent) => start.AddSeconds(Week * (100 - percent) / 100);

    public QuotaAlertTests() => Clock.Use("UTC");
    public override void Dispose() { Clock.Use(null); base.Dispose(); }

    sealed class FakeNotifier : INotifier
    {
        public bool Allowed = true;
        /// 等系统答复权限期间发生的事。
        public Action WhileAsking = () => { };
        public Msg? Failure;
        public List<string> Bodies = [];
        public int Registered;
        public bool IsAllowed { get { WhileAsking(); return Allowed; } }
        public bool Register() { Registered++; return Allowed; }
        public Task Send(string title, string body) { if (Failure is { } failure) throw new MsgException(failure); Bodies.Add(body); return Task.CompletedTask; }
    }

    /// 几个来源、一份设置、一个假的通知中心；`Restart` 相当于重新打开应用。
    sealed class Desk
    {
        public AlertSettings Settings = new() { On = true };
        public readonly FakeNotifier Notifier = new();
        public QuotaAlerts Alerts;
        public List<QuotaEntry> Entries = [];
        public int Saves;

        public Desk() => Alerts = Open();
        QuotaAlerts Open() => new(Settings, Notifier, () => Entries, () => Saves++);
        public void Restart() { Settings = JsonSerializer.Deserialize<AlertSettings>(JsonSerializer.Serialize(Settings))!; Alerts = Open(); }
        public string? Record => Settings.Sent?.GetRawText();

        /// 刷新一轮，返回这轮发出的通知。
        public List<string> See(DateTimeOffset now, params QuotaEntry[] entries)
        {
            Entries = [.. entries];
            var before = Notifier.Bodies.Count;
            Alerts.Check(() => now).GetAwaiter().GetResult();
            return Notifier.Bodies[before..];
        }
    }

    static QuotaWindow Read(double remaining, double hours = 0, string id = "weekly", Msg? label = null, double? duration = Week, DateTimeOffset? at = null) =>
        new(id, label ?? Msg.Of("window.weekly"), 100 - remaining, at ?? start.AddSeconds(Week + hours * 3600), duration);
    static Msg Pool(string name, string kind = "scoped") => Msg.Of($"window.{kind}.weekly", ("name", name));

    static QuotaEntry Entry(DateTimeOffset at, params QuotaWindow[] windows) => Of("claude-1", "claude", at, windows);
    static QuotaEntry Other(string id, DateTimeOffset at, params QuotaWindow[] windows) => Of(id, "claude", at, windows);
    static QuotaEntry Of(string id, string provider, DateTimeOffset at, params QuotaWindow[] windows) => new(new() { Id = id, Provider = provider }, new() { Snapshot = new(null, at) { Windows = [.. windows] } });
    static QuotaEntry Failed(QuotaEntry entry) { entry.State.Error = "x"; return entry; }
    static int Lines(List<string> sent) => sent.Sum(s => s.Split('\n').Length);

    [Theory]
    [InlineData(70, 86, null), InlineData(38, 71, Kind.TooFast), InlineData(38, 50, null), InlineData(33, 50, Kind.TooFast), InlineData(40, 80, null), InlineData(10, 36, Kind.NearlyOut), InlineData(10, 20, Kind.NearlyOut), InlineData(5, 14, null)]
    [InlineData(10, 19.9, null), InlineData(10.1, 90, Kind.TooFast), InlineData(0, 50, Kind.NearlyOut), InlineData(39.9, 99.9, Kind.TooFast), InlineData(39.9, 100, null), InlineData(30, 100.6, null), InlineData(8, 100, Kind.NearlyOut)]
    public void Rule(double remaining, double timeLeft, Kind? expected) => Assert.Equal(expected, KindOf(remaining, timeLeft));

    [Fact] public void EachKindOncePerCycle()
    {
        var desk = new Desk();
        Assert.Equal([0, 1, 0, 1, 0], new[] { (71.0, 60.0), (50, 33), (48, 28), (40, 10), (39, 4) }.Select(x => desk.See(Left(x.Item1), Entry(Left(x.Item1), Read(x.Item2))).Count));
    }

    [Fact] public void NearlyOutSilencesTooFast()
    {
        var desk = new Desk();
        Assert.Single(desk.See(Left(60), Entry(Left(60), Read(9))));
        // 厂商把数字调回来一点，或者用了重置卡
        Assert.Empty(desk.See(Left(59), Entry(Left(59), Read(20))));
    }

    [Fact] public void RemembersAcrossRestarts()
    {
        var desk = new Desk();
        Assert.Single(desk.See(Left(50), Entry(Left(50), Read(33))));
        desk.Restart();
        Assert.Empty(desk.See(Left(49), Entry(Left(49), Read(32))));
        Assert.Single(desk.See(Left(40), Entry(Left(40), Read(8))));
        desk.Restart();
        Assert.Empty(desk.See(Left(39), Entry(Left(39), Read(7))));
    }

    [Fact] public void AlertsAgainAfterTheReset()
    {
        var desk = new Desk();
        Assert.Single(desk.See(Left(40), Entry(Left(40), Read(8))));
        // 重置时间差几分钟，还是这个周期
        Assert.Empty(desk.See(Left(39), Entry(Left(39), Read(8, 0.1))));
        var next = Left(-50); // 下个周期过了一半
        Assert.Single(desk.See(next, Entry(next, Read(33, 168))));
    }

    /// 用了会重开一周的重置卡：没到原来的重置时间就换了周期。
    [Fact] public void AlertsAgainWhenTheCycleRestartsEarly()
    {
        var desk = new Desk();
        var (restarted, later) = (Left(60), Left(60).AddSeconds(Week * 0.3));
        Assert.Single(desk.See(restarted, Entry(restarted, Read(8))));
        Assert.Single(desk.See(later, Entry(later, Read(9, at: restarted.AddSeconds(Week)))));
    }

    /// 重置时间一下子晚了 6 小时以上，例如换登了另一个账号：按新的周期算，不漏掉。
    [Fact] public void AlertsAgainWhenTheResetJumpsLater()
    {
        var desk = new Desk();
        var later = Left(50).AddHours(2);
        Assert.Single(desk.See(Left(50), Entry(Left(50), Read(8))));
        Assert.Single(desk.See(later, Entry(later, Read(8, 48))));
        Assert.Empty(desk.See(later, Entry(later, Read(8, 48))));
    }

    [Fact] public void IgnoresFailedAndOldResults()
    {
        var (desk, now) = (new Desk(), Left(50));
        Assert.Empty(desk.See(now, Failed(Entry(now, Read(5)))));
        Assert.Empty(desk.See(now, Entry(now.AddHours(-1), Read(5))));
        Assert.Single(desk.See(now, Entry(now.AddMinutes(-10), Read(5))));
    }

    [Fact] public void OnlyWeeklyQuotas()
    {
        var now = Left(50);
        Assert.Empty(new Desk().See(now, Entry(now, Read(2, id: "5h", label: Msg.Of("window.fiveHour"), duration: 5 * 3600, at: now.AddHours(3)), Read(2, id: "month", duration: 30 * 86400, at: now.AddDays(15)), Read(2, id: "plan", duration: null))));
    }

    [Fact] public void MergesSourcesAndPools()
    {
        var now = Left(50);
        var sent = new Desk().See(now, Entry(now, Read(33)), Of("agy", "antigravity", now, Read(30, id: "gemini-weekly", label: Pool("Gemini")), Read(6, id: "3p-weekly", label: Pool("Claude", "pool"))));
        Assert.Equal((1, 2), (sent.Count, Lines(sent)));
    }

    // MARK: 两端共用的样例

    sealed record Samples(DateTimeOffset Start, List<Case> Cases);
    public sealed record Case(string Name, List<Step> Steps) { public override string ToString() => Name; }
    public sealed record Step(double At, List<Reading> Sources, List<string> Sent);
    public sealed record Reading(string Id, string Provider, string? Account, double? FetchedAt, bool IsFailed, List<Window> Windows);
    public sealed record Window(string Id, string Kind, string? Pool, double Minutes, double Remaining, double ResetsAt);
    static readonly Samples samples = JsonSerializer.Deserialize<Samples>(File.ReadAllBytes(Path.Combine(Repository(), "Tests", "Fixtures", "alerts", "alerts.json")), JsonSerializerOptions.Web)!;
    public static TheoryData<string> CaseNames => [.. samples.Cases.Select(c => c.Name)];

    /// 两种提醒都打开；每一步前重启一次应用。
    [Theory, MemberData(nameof(CaseNames))] public async Task SharedSamples(string name)
    {
        var desk = new Desk { Settings = new() { On = true, FiveHourOn = true } };
        static DateTimeOffset At(double minutes) => samples.Start.AddMinutes(minutes);
        foreach (var step in samples.Cases.Single(c => c.Name == name).Steps)
        {
            desk.Entries = [.. step.Sources.Select(s => new QuotaEntry(new() { Id = s.Id, Provider = s.Provider }, new()
            {
                Error = s.IsFailed ? (Msg)"x" : null,
                Snapshot = new(null, At(s.FetchedAt ?? step.At))
                {
                    AccountKey = s.Account,
                    Windows = [.. s.Windows.Select(w => new QuotaWindow(w.Id, w.Pool is null ? Msg.Of("window." + w.Kind) : Msg.Of("window.scoped." + w.Kind, ("name", w.Pool), ("hours", 3)), 100 - w.Remaining, At(w.ResetsAt), w.Minutes * 60))],
                },
            }))];
            desk.Restart();
            var sent = await desk.Alerts.Check(() => At(step.At));
            Eq($"第 {step.At} 分钟", sent.Select(a => $"{a.Source} {(a.Kind == Kind.FiveHour ? "fiveHour" : "weekly")}"), step.Sent);
        }
    }

    /// 两个开关各管各的，都默认关。
    [Theory, InlineData(false, false, ""), InlineData(true, false, "NearlyOut"), InlineData(false, true, "FiveHour"), InlineData(true, true, "NearlyOut FiveHour")]
    public async Task SwitchesAreSeparate(bool weekly, bool fiveHour, string kinds)
    {
        var now = Left(50);
        var desk = new Desk { Settings = new() };
        if (weekly) desk.Settings.On = true;
        if (fiveHour) desk.Settings.FiveHourOn = true;
        desk.Restart();
        desk.Entries = [Entry(now, Read(5), Read(5, id: "5h", label: Msg.Of("window.fiveHour"), duration: 5 * 3600, at: now.AddHours(2)))];
        Assert.Equal(kinds, string.Join(' ', (await desk.Alerts.Check(() => now)).Select(a => a.Kind)));
    }

    // MARK: 时点

    /// 剩余时间按要发的这一刻算：读到时还剩 20%，10 分钟后就不够了。恰好 20% 照发。
    [Fact] public void TimeLeftIsMeasuredWhenSending()
    {
        var (desk, now) = (new Desk(), Left(20));
        Assert.Empty(desk.See(now.AddMinutes(10), Entry(now, Read(8))));
        Assert.Single(desk.See(now, Entry(now.AddMinutes(-10), Read(8))));
    }

    /// 时钟往回调过，读数的时间在将来。
    [Fact] public void IgnoresReadingsFromTheFuture() => Assert.Empty(new Desk().See(Left(50), Entry(Left(50).AddHours(1), Read(8))));

    /// 等系统答复权限期间关掉了提醒、额度变了、时间过了，都照答复之后的算。
    [Fact] public async Task ChecksAgainAfterWaitingForPermission()
    {
        var now = Left(50);
        var desk = new Desk();
        desk.Notifier.WhileAsking = () => desk.Alerts.Set(Period.Weekly, false).Wait();
        Assert.Empty(desk.See(now, Entry(now, Read(8))));

        desk = new();
        desk.Notifier.WhileAsking = () => desk.Entries = [Entry(now, Read(90))];
        Assert.Empty(desk.See(now, Entry(now, Read(8))));

        desk = new();
        var clock = Left(20);
        desk.Notifier.WhileAsking = () => clock = clock.AddMinutes(1);
        desk.Entries = [Entry(clock, Read(8))];
        await desk.Alerts.Check(() => clock);
        Assert.Empty(desk.Notifier.Bodies);
    }

    // MARK: 周期

    /// 周期刚开始，或者重置时间比一整周还远：没有过去的时间，算不出速度。剩余额度照样看。
    [Theory, InlineData(0), InlineData(1)] public void NoSpeedBeforeTheCycleStarts(double ahead)
    {
        var desk = new Desk();
        Assert.Empty(desk.See(start, Entry(start, Read(30, ahead))));
        Assert.Single(desk.See(start, Entry(start, Read(8, ahead))));
    }

    /// 厂商校正重置时间，和额度历史一样算同一个周期；一次次小的校正加起来、校正了又改回来也是。
    [Theory, InlineData(-7.0), InlineData(-30.0), InlineData(-7.0, 0.0), InlineData(5.0, 10.0, 15.0, 20.0), InlineData(-5.0, -10.0, -15.0)]
    public void CorrectedResetTimeIsTheSameCycle(params double[] hours)
    {
        var (desk, first) = (new Desk(), Left(60));
        Assert.Single(desk.See(first, Entry(first, Read(8))));
        foreach (var (step, hour) in hours.Index())
        {
            var now = first.AddMinutes((step + 1) * 10);
            desk.Restart();
            Assert.Empty(desk.See(now, Entry(now, Read(8, hour))));
        }
    }

    // MARK: 哪些算周额度、怎么合并

    /// Cursor 的月度账期只有 7 天时，还是月度额度。
    [Fact] public void ShortMonthlyCycleIsNotWeekly()
    {
        var now = Iso("2027-01-03T00:00:00Z")!.Value;
        var snapshot = GrokBotProvider.ReadMonthly(J("""{"membershipType":"pro","billingCycleStart":"2027-01-01T00:00:00.000Z","billingCycleEnd":"2027-01-08T00:00:00.000Z","individualUsage":{"plan":{"totalPercentUsed":95}}}"""), now);
        Assert.Equal([Week], snapshot.Windows.Select(w => w.DurationSeconds!.Value));
        Assert.Empty(Pending([new(new() { Id = "g", Provider = "grokbot" }, new() { Snapshot = snapshot })], Period.Weekly, [], now));
    }

    /// 同一个账号加了两遍：同一次重置只说一次，两个来源先后刷新也一样。
    [Fact] public void SameProviderSameResetIsOneAlert()
    {
        var now = Left(50);
        var desk = new Desk();
        Assert.Equal(1, Lines(desk.See(now, Entry(now, Read(7)), Other("b", now, Read(6)))));
        Assert.Empty(desk.See(now, Entry(now, Read(7)), Other("b", now, Read(6))));

        desk = new();
        Assert.Single(desk.See(now, Entry(now, Read(33)), Other("b", now, Read(90))));
        Assert.Empty(desk.See(now, Entry(now, Read(90)), Other("b", now, Read(33))));
        Assert.Single(desk.See(now, Entry(now, Read(90)), Other("b", now, Read(9)))); // 更急的还要说
    }

    /// 合并时写的是哪个来源，以后删掉它，剩下的也不重发；一起记下的来源，重置时间再校正也认得。
    [Fact] public void RemovingASourceDoesNotRepeat()
    {
        var (now, later) = (Left(50), Left(50).AddMinutes(10));
        foreach (var (low, lower) in new[] { (7.0, 6.0), (33, 32) })
            foreach (var steps in new double[][] { [0], [-30], [5, 10], [-5, -10] })
            {
                var one = new Desk();
                Assert.Single(one.See(now, Entry(now, Read(lower)), Other("b", now, Read(low))));
                one.Restart();
                foreach (var hours in steps) Assert.Empty(one.See(later, Other("b", later, Read(lower, hours))));
            }
        // 全删了，换一个来源重新添加同一个账号，也还是这一次重置
        var desk = new Desk();
        Assert.Single(desk.See(now, Entry(now, Read(6))));
        Assert.Empty(desk.See(later));
        Assert.Empty(desk.See(later, Other("b", later, Read(6))));
        // 到了下个周期照常提醒
        Assert.Single(desk.See(Left(-50), Other("b", Left(-50), Read(6, 168))));
    }

    /// 同一个账号的第二个来源晚一轮才读到，之后两边的重置时间一起校正：还是只说一次，删掉先来的那个也一样。
    [Theory, CombinatorialCorrections] public void LateSourceFollowsCorrections(double[] hours, bool removed)
    {
        var first = Left(60);
        for (var skipped = 0; skipped < hours.Length; skipped++) // 第二个来源在第几次校正时才出现
            foreach (var gap in new[] { 0.0, 5 })
            {
                var desk = new Desk();
                Assert.Single(desk.See(first, Entry(first, Read(8))));
                foreach (var (step, hour) in hours.Index())
                {
                    var now = first.AddMinutes((step + 1) * 2);
                    var (a, b) = (Entry(now, Read(7, hour)), Other("b", now, Read(6, hour + gap)));
                    // 晚来的先有一次过时的读数，不算读到
                    var old = Other("b", now.AddHours(-1), Read(6, hour + 24));
                    desk.Restart();
                    Assert.True(desk.See(now, a, step < skipped ? old : b).Count == 0, $"{skipped} {gap} {hour}");
                    // 同一轮之后再删，剩下的自己跟着校正
                    if (removed && step >= skipped) Assert.Empty(desk.See(now, b));
                }
            }
    }

    sealed class CombinatorialCorrections : Xunit.Sdk.DataAttribute
    {
        public override IEnumerable<object[]> GetData(System.Reflection.MethodInfo method) =>
            from hours in new double[][] { [0, -7], [0, 5, 10], [0, -30], [0, -5, -10], [-7], [5, 10], [5, 10, 15] } from removed in new[] { false, true } select new object[] { hours, removed };
    }

    /// 先来的删掉以后，剩下的继续校正，再加进来的也认得。
    [Fact] public void CorrectionsOutliveTheFirstSource()
    {
        var (desk, now) = (new Desk(), Left(60));
        Assert.Single(desk.See(now, Entry(now, Read(6))));
        Assert.Empty(desk.See(now, Entry(now, Read(6)), Other("b", now, Read(6))));
        foreach (var hour in new[] { 5, 10 }) Assert.Empty(desk.See(now, Other("b", now, Read(6, hour))));
        Assert.Empty(desk.See(now, Other("c", now, Read(6, 10))));
    }

    /// 晚来的来源只跟着，不扩大范围：和提醒的那一次相差超过 6 小时的账号、同一来源里别的额度池，照样提醒。
    [Fact] public void LateSourcesDoNotWidenTheCycle()
    {
        var now = Left(60);
        var desk = new Desk();
        Assert.Single(desk.See(now, Entry(now, Read(6))));
        Assert.Empty(desk.See(now, Entry(now, Read(6)), Other("b", now, Read(6, 5))));
        Assert.Single(desk.See(now, Entry(now, Read(6)), Other("b", now, Read(6, 5)), Other("c", now, Read(6, 10))));

        desk = new();
        Assert.Single(desk.See(now, Entry(now, Read(6))));
        Assert.Empty(desk.See(now, Other("b", now, Read(90), Read(90, 48, "other"))));
        Assert.Single(desk.See(now, Other("b", now, Read(90), Read(6, 48, "other"))));
    }

    /// 一个来源的主池已经说过或者合并掉了，剩得再少也不能挤掉它另一个独立重置的池。
    [Fact] public void ACoveredPoolDoesNotHideAnother()
    {
        var now = Left(60);
        QuotaWindow Opus(double remaining) => Read(remaining, 48, "opus-weekly", Pool("Opus"));
        foreach (var covered in new[] { 90.0, 9, 5 })
        {
            var one = new Desk();
            Assert.Single(one.See(now, Entry(now, Read(6))));
            Assert.Empty(one.See(now, Entry(now, Read(6)), Other("b", now, Read(covered), Opus(90))));
            var sent = Assert.Single(one.See(now, Entry(now, Read(6)), Other("b", now, Read(covered), Opus(8))));
            Assert.True(sent.Contains("Opus") && !sent.Contains('\n'), $"{covered}");
            Assert.Empty(one.See(now, Entry(now, Read(6)), Other("b", now, Read(covered), Opus(7))));
        }
        // 同一轮里合并掉的也一样；次序不影响
        foreach (var first in new[] { false, true })
        {
            var (both2, a, b) = (new Desk(), Entry(now, Read(3)), Other("b", now, Read(5), Opus(8)));
            var sent = first ? both2.See(now, b, a) : both2.See(now, a, b);
            Assert.Equal((1, 2), (sent.Count, Lines(sent)));
            Assert.Empty(both2.See(now, a, b));
        }
        // 同一个来源的两个池都够条件，还是只说更急的一条，之后另一个也不再说
        var (desk, both) = (new Desk(), Entry(now, Read(5), Opus(8)));
        Assert.Equal(1, Lines(desk.See(now, both)));
        Assert.Empty(desk.See(now, both));
        // 因为名额没说成的池，也不能挡住别的来源里同一次重置的池
        Assert.Equal(2, Lines(new Desk().See(now, both, Other("b", now, Opus(9)))));
    }

    /// 快照是刚读的，里面的窗口却已经过了重置时间：不能改记录，也不能把新来源记进来。没过期的照常跟着改，哪怕剩余时间不够 20%。
    [Fact] public void ExpiredWindowsDoNotMoveTheRecord()
    {
        var (desk, now, late) = (new Desk(), Left(50), start.AddSeconds(Week - 3600));
        QuotaWindow Low(double hour) => Read(6, at: late.AddHours(hour));
        Assert.Single(desk.See(now, Entry(now, Read(6))));
        var original = desk.Record;
        foreach (var hour in new[] { -1, 0 })
        {
            Assert.Empty(desk.See(late, Entry(late, Low(hour)), Other("b", late, Low(hour))));
            Assert.Equal(original, desk.Record);
        }
        Assert.Empty(desk.See(late, Entry(late, Low(3)), Other("b", late, Low(3))));
        Assert.NotEqual(original, desk.Record);
        // 主池过期了，说的是另一个池，照样写明是哪个
        Assert.Contains("Opus", Assert.Single(desk.See(late, Other("b", late, Low(-1), Read(8, id: "opus-weekly", label: Pool("Opus"), at: late.AddHours(60))))));
    }

    /// 晚来的来源也守优先级：说过“快用完了”不再说“用得太快”；反过来还能说更急的，只说一次。
    [Fact] public void LateSourceKeepsThePriority()
    {
        var now = Left(60);
        foreach (var (first, late, last) in new[] { (8.0, 30.0, 0), (30, 30, 0), (30, 9, 1) })
        {
            var desk = new Desk();
            int See(double hour, double other) => desk.See(now, Entry(now, Read(first, hour)), Other("b", now, Read(other, hour))).Count;
            Assert.Single(desk.See(now, Entry(now, Read(first))));
            Assert.Equal((0, last, 0), (See(0, 90), See(-7, late), See(-14, late)));
        }
    }

    /// 刷新失败的、过时的、来自将来的读数，不能改动记下的周期。
    [Fact] public void UnusableReadingsDoNotMoveTheRecord()
    {
        var (now, second, third) = (Left(50), Left(50).AddMinutes(1), Left(50).AddMinutes(2));
        foreach (var (age, failed) in new[] { (1, false), (-1, false), (0, true) })
            foreach (var hours in new[] { -7, 5, 7, 168 })
            {
                var desk = new Desk();
                Assert.Single(desk.See(now, Entry(now, Read(6))));
                var record = desk.Record;
                QuotaEntry Bad(QuotaEntry entry) => failed ? Failed(entry) : entry;
                Assert.Empty(desk.See(second, Bad(Entry(second.AddHours(-age), Read(6, hours)))));
                Assert.Equal(record, desk.Record);
                // 同一次重置的另一个来源，读数不能用时也不记进来
                Assert.Empty(desk.See(second, Bad(Other("b", second.AddHours(-age), Read(6)))));
                Assert.Equal(record, desk.Record);
                desk.Restart();
                Assert.True(desk.See(third, Entry(third, Read(6))).Count == 0, $"{age} {hours}");
            }
    }

    /// 两个账号的重置时间不同，各提醒各的；不同厂商同时重置也是。
    [Fact] public void OtherAccountsAndProvidersAreSeparate()
    {
        var now = Left(50);
        var sent = new Desk().See(now, Entry(now, Read(6)), Other("b", now, Read(6, 24)), Of("x", "codex", now, Read(6)));
        Assert.Equal((1, 3), (sent.Count, Lines(sent)));
    }

    // MARK: 记录、权限和开关

    /// 提醒记录读不出来：照常启动，重新记，留下原样的一份并写明；别的设置不受影响。
    [Theory, InlineData("\"not a list\""), InlineData("[{}]"), InlineData("[{\"Provider\":\"claude\",\"Kind\":\"Later\",\"Source\":\"a\",\"ResetsAt\":\"2026-12-27T14:00:00Z\",\"Sources\":{}}]"), InlineData("[null]"),
        InlineData("[{\"Provider\":\"claude\",\"Kind\":\"TooFast\",\"Source\":\"a\",\"ResetsAt\":\"2026-12-27T14:00:00Z\",\"Sources\":{\"a\":null}}]")]
    public void UnreadableRecordStartsOver(string broken)
    {
        var (desk, now) = (new Desk(), Left(50));
        desk.Settings = new() { On = true, Sent = J(broken) };
        desk.Restart();
        Assert.Equal(("settings.alerts.recordLost", broken, true), (desk.Alerts.Problem?.Key, desk.Settings.Broken?.GetRawText(), desk.Alerts.IsAnyOn));
        Assert.Single(desk.See(now, Entry(now, Read(5))));
        desk.Restart();
        Assert.Null(desk.Alerts.Problem);
        Assert.Empty(desk.See(now, Entry(now, Read(5))));
    }

    /// 没发出去的不算提醒过。
    [Fact] public void RetriesWhatWasNotSent()
    {
        var (desk, now) = (new Desk(), Left(50));
        var low = Entry(now, Read(5));
        desk.Notifier.Allowed = false;
        Assert.Empty(desk.See(now, low));
        Assert.True(desk.Alerts.IsDenied);
        (desk.Notifier.Allowed, desk.Notifier.Failure) = (true, "boom");
        Assert.Empty(desk.See(now, low));
        Assert.Equal(Msg.Of("settings.alerts.failed", ("reason", "boom")).Text, desk.Alerts.Problem?.Text);
        desk.Notifier.Failure = null;
        Assert.Single(desk.See(now, low));
        Assert.True(desk.Alerts.Problem is null && !desk.Alerts.IsDenied);
    }

    /// 默认关闭，不打开就不碰系统的通知；打开时马上看一次。
    [Fact] public async Task OffByDefault()
    {
        var desk = new Desk { Settings = new() };
        desk.Restart();
        desk.Notifier.WhileAsking = () => Assert.Fail("没打开就问了系统");
        Assert.Empty(desk.See(Left(50), Entry(Left(50), Read(5))));
        Assert.Equal((false, 0), (desk.Alerts.IsAnyOn, desk.Notifier.Registered));
        desk.Notifier.WhileAsking = () => { };
        var now = DateTimeOffset.Now;
        desk.Entries = [Entry(now, Read(5, at: now.AddDays(3)))];
        await desk.Alerts.Set(Period.Weekly, true);
        Assert.Equal((true, 1, 1), (desk.Settings.On, desk.Notifier.Registered, desk.Notifier.Bodies.Count));
    }

    /// 没有变化时不反复写设置文件。
    [Fact] public void QuietRoundsDoNotSave()
    {
        var (desk, now) = (new Desk(), Left(50));
        desk.See(now, Entry(now, Read(5)));
        var saves = desk.Saves;
        for (var i = 1; i < 5; i++) desk.See(now.AddMinutes(i), Entry(now.AddMinutes(i), Read(5)));
        Assert.Equal(saves, desk.Saves);
    }

    [Fact] public void Wording()
    {
        string Written(QuotaEntry entry, string zone = "UTC") { Clock.Use(zone); return Text(Enum.GetValues<Period>().SelectMany(p => Pending([entry], p, [], Left(50))).First()); }
        var now = Left(50);
        // 过了 84 小时、还剩 33%：再过 41 小时用完，是周五。
        Eq("太快", Written(Entry(now, Read(33))), "Claude 周额度用得偏快，还剩 33%，按目前速度周五用完，周日才重置");
        Eq("快用完", Written(Entry(now, Read(10))), "Claude 周额度只剩 10%，周日 14:00 重置");
        Eq("时区", Written(Entry(now, Read(10)), "Asia/Tokyo"), "Claude 周额度只剩 10%，周日 23:00 重置");
        Eq("额度池", Written(Of("agy", "antigravity", now, Read(30, id: "gemini-weekly", label: Pool("Gemini")), Read(6, id: "3p-weekly", label: Pool("Claude", "pool")))), "Antigravity · Claude 周额度只剩 6%，周日 14:00 重置");
        var five = Read(8, id: "5h", label: Msg.Of("window.fiveHour"), duration: 5 * 3600, at: now.AddHours(2));
        Eq("5 小时", Written(Entry(now, five)), "Claude 5 小时额度只剩 8%，04:00 重置");
        foreach (var language in I18n.Languages)
        {
            I18n.Use(language);
            Assert.DoesNotContain("{", Written(Entry(now, five)));
            foreach (var remaining in new[] { 33.0, 5 }) Assert.DoesNotContain("{", Written(Entry(now, Read(remaining))));
        }
        I18n.Use("en-US");
        Eq("英文", Written(Entry(now, Read(10))), "Claude: only 10% of the weekly quota left, resets Sunday 14:00");
    }

    /// 拿额度历史的副本回放，走真正的 `Check`，只读。`PB_REPLAY_DB` 指向 `quota-history.sqlite` 的副本，`PB_REPLAY_OUT` 是输出文件；没设就跳过。
    [Fact] public void ReplaysQuotaHistory()
    {
        if (Environment.GetEnvironmentVariable("PB_REPLAY_DB") is not { Length: > 0 } path) return;
        using var db = Sql.Open(path, readOnly: true);
        // 窗口的种类只写在周期表的名称里。
        Dictionary<(string, string), Msg> labels = [];
        Dictionary<string, string> providers = [];
        foreach (var (source, window, label, provider) in db.Rows("SELECT source_id, window_id, window_label, provider_id FROM quota_cycles ORDER BY last_seen_at", r => (r.GetString(0), r.GetString(1), r.GetString(2), r.GetString(3))))
            (labels[(source, window)], providers[source]) = (Msg.Decode(label), provider);
        var samples = db.Rows("SELECT source_id, series_id, first_at, last_at, value, resets_at, duration_s FROM quota_samples WHERE unit='percent' ORDER BY first_at",
            r => (Source: r.GetString(0), Window: r.GetString(1), First: r.GetInt64(2), Last: r.GetInt64(3), Used: r.GetDouble(4), Reset: r.IsDBNull(5) ? (long?)null : r.GetInt64(5), Duration: r.IsDBNull(6) ? (double?)null : r.GetDouble(6)));
        var (from, to) = (samples.Min(s => s.First), samples.Max(s => s.Last));
        List<string> output = [];
        var desk = new Desk();
        var bySource = samples.GroupBy(s => s.Source).Where(g => providers.ContainsKey(g.Key)).OrderBy(g => g.Key, StringComparer.Ordinal).Select(g => (g.Key, Samples: g.ToList())).ToList();
        // 每 2 分钟一轮，加上每段数值的两头；一轮里各来源、各窗口一起看。
        SortedSet<long> times = [.. samples.SelectMany(s => new[] { s.First, s.Last })];
        for (var at = from; at <= to; at += 120_000) times.Add(at);
        foreach (var time in times)
        {
            var now = DateTimeOffset.FromUnixTimeMilliseconds(time);
            var sent = desk.See(now, [.. bySource.Select(s => Of(s.Key, providers[s.Key], now, [.. s.Samples.Where(x => x.First <= time && time <= x.Last && labels.ContainsKey((s.Key, x.Window)))
                .Select(x => new QuotaWindow(x.Window, labels[(s.Key, x.Window)], x.Used, x.Reset is { } r ? DateTimeOffset.FromUnixTimeMilliseconds(r) : null, x.Duration))]))]);
            output.AddRange(sent.SelectMany(body => body.Split('\n')).Select(line => $"{now:u} {line}"));
        }
        output.Add($"{DateTimeOffset.FromUnixTimeMilliseconds(from):u} → {DateTimeOffset.FromUnixTimeMilliseconds(to):u}，{samples.Count} 段读数，{times.Count} 轮，{desk.Notifier.Bodies.Count} 条通知");
        File.WriteAllLines(Environment.GetEnvironmentVariable("PB_REPLAY_OUT")!, output);
    }
}
