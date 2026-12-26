using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using static PulseBar.TestTools;

namespace PulseBar;

/// “1% ≈ Token”和之前相比。样例和 macOS 版的 QuotaTrendTests 相同，预期值照 docs/local-usage.md 第十四节手算。
public sealed class PointEstimateTests : ChineseTests
{
    const double Week = 7 * 86400;

    /// 从旧到新：几个点，每个点的费用和 token。
    static UsageTotals[] Points(params (int Count, double Cost, long Tokens)[] groups) =>
        [.. groups.SelectMany(g => Enumerable.Repeat(new UsageTotals(0, 0, g.Tokens, 0, g.Cost, 0), g.Count))];

    /// 40 个点共 $75、1.4 亿 token。最近每 1% $1.5，折合 1.5 × 140M / 75 = 2.8M；之前 $2，折合 3,733,333。
    /// 直接比 token 会得出少一半，其中一部分只是缓存读少了。
    [Fact] public void LessIsMeasuredInCostNotTokens()
    {
        var estimate = PointEstimate.Of(Points((30, 2, 4_000_000), (10, 1.5, 2_000_000)))!;
        var compared = estimate.Compared!;
        Assert.Equal((2_800_000, 1.5), (estimate.PerPoint.Tokens, estimate.PerPoint.Cost));
        Assert.Equal((PointChange.Less, -0.25), (compared.Direction, compared.Change));
        Assert.Equal((30, 3_733_333), (compared.EarlierPoints, compared.EarlierTokens));
        Assert.Equal([.. Enumerable.Repeat(3_733_333L, 6), 2_800_000, 2_800_000], compared.Dots);
    }

    [Theory, InlineData(1.2, "More"), InlineData(1.16, "More"), InlineData(1.14, "Steady"), InlineData(1, "Steady"), InlineData(0.86, "Steady"), InlineData(0.84, "Less")]
    public void FifteenPercentIsTheLine(double cost, string direction)
    {
        var compared = PointEstimate.Of(Points((20, 1, 1_000_000), (10, cost, 1_000_000)))!.Compared!;
        Assert.Equal((direction, 20), ($"{compared.Direction}", compared.EarlierPoints));
        Assert.Equal(cost - 1, compared.Change, 9);
    }

    /// 大数字从 5 个点起显示，满 30 个点才比较；之前的部分取 20、25、30 个点，多出来的最旧几个不用。
    [Fact] public void ComparisonNeedsThirtyPoints()
    {
        Assert.Null(PointEstimate.Of(Points((4, 1, 100))));
        Assert.Equal(100, PointEstimate.Of(Points((5, 1, 100)))!.PerPoint.Tokens);
        var few = PointEstimate.Of(Points((19, 3, 300), (10, 1, 100)))!;
        Assert.Equal((100, null), (few.PerPoint.Tokens, few.Compared));
        Assert.Equal(20, PointEstimate.Of(Points((20, 3, 300), (10, 1, 100)))!.Compared!.EarlierPoints);
        var compared = PointEstimate.Of(Points((4, 90, 100), (20, 3, 300), (10, 1, 100)))!.Compared!;
        Assert.Equal((20, 300, 6), (compared.EarlierPoints, compared.EarlierTokens, compared.Dots.Length));
    }

    /// 四项各自取整再相加：每项 30 个 0、10 个 1，最近每 1% 折合 10 / 40 = 0.25，各自取整都是 0；用总数算会得到 1。
    /// 正好一半时进位：3 个 token 分给 2 个点，每项 1.5 → 2。
    [Fact] public void EachPartIsRoundedOnItsOwn()
    {
        UsageTotals none = new(0, 0, 0, 0, 1, 0), one = new(1, 1, 1, 1, 1, 0);
        Assert.Equal(0, PointEstimate.Of([.. Enumerable.Repeat(none, 30), .. Enumerable.Repeat(one, 10)])!.PerPoint.Tokens);
        Assert.Equal(new(2, 2, 2, 2, 0.5, 0), new UsageTotals(3, 3, 3, 3, 1, 0).DividedBy(2));
    }

    /// 说明里写实际用了几个点，刚开始记录时不到 10 个。
    [Theory, InlineData(5, 5), InlineData(9, 9), InlineData(10, 10), InlineData(40, 10)]
    public void NoteSaysHowManyPointsWereUsed(int count, int used)
    {
        var estimate = PointEstimate.Of(Points((count, 1, 100)));
        Assert.Equal($"1% 的 token 和费用按最近用掉的 {used}% 估算，只含本机。", TrendCard.EstimateNote(estimate, false).Text);
        Assert.Equal($"1% 的 token 和费用按最近用掉的 {used}% 估算，已含同步的其他电脑。", TrendCard.EstimateNote(estimate, true).Text);
        Assert.Equal("1% 的 token 和费用是估算，只含本机。", TrendCard.EstimateNote(null, false).Text);
    }

    /// 有一个模型查不到价格：不比较，大数字用最近 10 个点直接平均。
    [Fact] public void UnpricedModelsAreNotCompared()
    {
        var usage = Points((30, 2, 4_000_000), (10, 1, 1_000_000));
        usage[5].Unpriced = 10;
        var estimate = PointEstimate.Of(usage)!;
        Assert.Null(estimate.Compared);
        Assert.Equal(new(0, 0, 1_000_000, 0, 1, 0), estimate.PerPoint);
    }

    /// 之前或最近全在别处用，本机没有用量。
    [Fact] public void UsageElsewhereIsNotCompared()
    {
        var estimate = PointEstimate.Of(Points((30, 0, 0), (10, 1, 1_000_000)))!;
        Assert.Equal((1_000_000, null), (estimate.PerPoint.Tokens, estimate.Compared));
        Assert.Null(PointEstimate.Of(Points((30, 1, 1_000_000), (10, 0, 0))));
    }

    /// 每条隔 10 分钟，返回“第几条-第几条/几个点平分”。
    static string Gained(double usedUntil, params (double Value, int Cycle)[] readings)
    {
        var start = DateTimeOffset.FromUnixTimeSeconds(DateTimeOffset.UtcNow.ToUnixTimeSeconds());
        var samples = readings.Select((r, i) => new QuotaSample("weekly", QuotaSample.Percent, start.AddMinutes(10 * i), start.AddMinutes(10 * i + 5), r.Value, start.AddDays(3 + 7 * r.Cycle), Week)).ToList();
        var points = QuotaTrend.Quota(samples, start.AddDays(1), TimeZoneInfo.Utc, start.AddMinutes(10 * usedUntil))!.GainedPoints;
        return string.Join(" ", points.Select(p => $"{(p.Start - start).TotalMinutes / 10}-{(p.End - start).TotalMinutes / 10}/{p.SharedBy}"));
    }

    /// 每个周期第一次涨只当起点；回落、换周期都断开；一次涨 2 个点的平分同一段时间；还没统计到的不算。
    [Fact] public void GainedPointsStopAtEveryReset()
    {
        Assert.Equal("1-2/1 2-3/2 2-3/2 5-6/1 8-9/1", Gained(9, (10, 0), (11, 0), (12, 0), (14, 0), (0, 0), (1, 0), (2, 0), (5, 1), (6, 1), (7, 1), (8, 1)));
        // 文档里的例子：上一周期停在 4，新周期依次看到 6、7、19，得到 7 → 19 的 12 个点。
        Assert.Equal(string.Join(" ", Enumerable.Repeat("3-4/12", 12)), Gained(9, (3, 0), (4, 0), (6, 1), (7, 1), (19, 1)));
        // 小数部分去掉；同周期内小幅回落也断开。
        Assert.Equal("1-3/1", Gained(9, (10.9, 0), (11.1, 0), (11.9, 0), (12.2, 0), (11.8, 0), (12, 0)));
        // 只留最新的 40 个：1 → 51 有 50 个点。
        Assert.Equal(string.Join(" ", Enumerable.Range(12, 40).Select(i => $"{i - 1}-{i}/1")), Gained(99, [.. Enumerable.Range(0, 52).Select(i => ((double)i, 0))]));
    }

    // MARK: 详情页

    static QuotaWindow Weekly(double used, DateTimeOffset reset) => new("weekly", Msg.Of("window.weekly"), used, reset, Week);

    /// 从日志和额度记录一路算到界面用的数。额度每 10 分钟涨 1%，每次涨之前正好有一次请求：
    /// 前 31 次写 100 token（$0.002238，共 232），后 10 次写 50（$0.001238，共 182），中间换过一次周期。
    [Theory, InlineData("claude"), InlineData("codex")] public async Task RecentPointsAreComparedForClaudeOnly(string provider)
    {
        string data = Temp(), logs = Temp();
        var start = new DateTimeOffset(DateTimeOffset.UtcNow.UtcDateTime.Date.AddDays(-2), TimeSpan.Zero);
        var reset = start.AddMinutes(200);
        List<string> log = [], off = [.. new[] { "claude", "codex", "agy", "copilot", "kimi", "opencode" }];
        foreach (var distro in Wsl.Running()) foreach (var home in Wsl.Homes(distro)) off.AddRange(off[..6].Select(kind => $"{kind}@{distro}/{Path.GetFileName(home)}"));
        ProviderSnapshot last = null!;
        using (var history = new QuotaHistory(Path.Combine(data, "quota-history.sqlite")))
            // 第一个周期 60…79，第二个 0…23；每个周期第一次涨只是起点，得 18 + 22 = 40 个点。
            for (var i = 0; i <= 43; i++)
            {
                var at = start.AddMinutes(10 * i);
                last = new(null, at) { Windows = [Weekly(i < 20 ? 60 + i : i - 20, i < 20 ? reset : reset.AddDays(7))] };
                history.Record("q", provider, last, at);
                log.Add(JsonSerializer.Serialize(new
                {
                    type = "assistant", sessionId = "s", cwd = "/p", timestamp = at.AddMinutes(-1), requestId = $"r{i}",
                    message = new { id = $"m{i}", model = provider == "claude" ? "claude-opus-5-5" : "gpt-6-sol", usage = new { input_tokens = 2, output_tokens = i > 33 ? 50 : 100, cache_read_input_tokens = 100, cache_creation_input_tokens = 30, cache_creation = new { ephemeral_5m_input_tokens = 10, ephemeral_1h_input_tokens = 20 } } },
                }));
            }
        Directory.CreateDirectory(Path.Combine(logs, "projects", "p"));
        File.WriteAllLines(Path.Combine(logs, "projects", "p", "a.jsonl"), log);
        File.WriteAllText(Path.Combine(data, "settings.json"), JsonSerializer.Serialize(new Settings
        {
            CustomUsage = [new("mine", LogKind.Claude, "Mine", "claude", logs, Custom: true)], DisabledUsage = off,
            Quotas = [new() { Id = "q", Provider = provider, UsageSources = ["mine"] }],
        }));

        using var state = new AppState(data);
        await state.RefreshUsage();
        Assert.Null(state.Error);
        var entry = state.Entries.Single();
        entry.State.Snapshot = last;
        QuotaDetails? details = null;
        for (var i = 0; i < 500 && (details = state.Details(entry)) is null; i++) await Task.Delay(10);
        Assert.Null(details!.Error);
        var per = details.PerPoint["weekly"];
        if (provider == "claude")
        {
            Assert.Equal(40, details.Windows["weekly"].GainedPoints.Length);
            // 40 个点共 30 × 232 + 10 × 182 = 8,780 token、30 × 2,238 + 10 × 1,238 = 79,520（百万分之一美元）。
            // 最近每 1%：8,780 / 79,520 × 1,238 = 136.7；之前：× 2,238 = 247.1。四项各自取整，差不超过 2。
            var compared = details.PointEstimates["weekly"].Compared!;
            Assert.InRange(per.Tokens, 135, 139);
            Assert.Equal(0.001238, per.Cost, 9);
            Assert.InRange(compared.EarlierTokens, 245, 249);
            Assert.Equal(-0.4468, compared.Change, 4); // 1,238 / 2,238 − 1
            Assert.Equal((PointChange.Less, 30, 8), (compared.Direction, compared.EarlierPoints, compared.Dots.Length));
        }
        else
        {
            // 当前周期从 0 涨到 23，期间 13 × 232 + 10 × 182 = 4,836。
            Assert.Empty(details.PointEstimates);
            Assert.InRange(per.Tokens, 4836 / 23 - 2, 4836 / 23 + 2);
        }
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

    /// 能比较时点“1%”那一格会展开；数据不足时没有下三角，点不了。
    [Theory, InlineData(40), InlineData(29)] public void ComparisonOpensOnlyWithEnoughData(int points)
    {
        Exception? failure = null;
        var data = Temp();
        var thread = new Thread(() =>
        {
            try { Check(); } catch (Exception e) { failure = e; }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
        thread.Join();
        Assert.Null(failure);

        void Check()
        {
            using var state = new AppState(data);
            I18n.Use("zh-CN"); // 新建的状态没有设过语言，会换成系统的
            var now = DateTimeOffset.Now;
            QuotaEntry entry = new(new() { Id = "q", Provider = "claude", UsageSources = [] }, new() { Snapshot = new(null, now) { Windows = [Weekly(30, now.AddDays(3))] } });
            QuotaDetails details = new() { Days = QuotaTrend.DayStarts(now, Clock.Zone) };
            details.Fill(new() { ["weekly"] = [new("weekly", QuotaSample.Percent, now.AddHours(-40), now, 30, null, Week)] }, now, Clock.Zone, null);
            details.Usage["weekly"] = new() { [details.Days[^1]] = new(1_000_000, 0, 0, 0, 1, 0) };
            details.Estimate("weekly", Points((points, 5, 9_500_000)));
            PopoverView view = new(state);
            FrameworkElement card = null!;
            void Layout() { card.Measure(new(380, double.PositiveInfinity)); card.Arrange(new(card.DesiredSize)); card.UpdateLayout(); }
            void Build() { card = TrendCard.Build(state, view, entry, details)!; Layout(); }
            Build();
            var closed = card.ActualHeight;
            Assert.Contains(Find<TextBlock>(card), x => x.Text == "9.5M");
            var tile = Find<Button>(card).SingleOrDefault(b => Find<TextBlock>(b).Any(x => x.Text == "1% ≈ Token"));
            Assert.Equal((points == 40, points == 40), (tile is not null, Find<TextBlock>(card).Any(x => x.Text is "持平" or Icons.Down)));
            if (tile is null) return;
            void Click() { tile.RaiseEvent(new(ButtonBase.ClickEvent)); Layout(); }
            Click();
            var open = card.ActualHeight;
            Assert.True(open > closed + 122);
            Build(); // 数据刷新时整页重搭，展开的仍然展开
            Assert.Equal(open, card.ActualHeight);
            tile = Find<Button>(card).Single(b => Find<TextBlock>(b).Any(x => x.Text == "1% ≈ Token"));
            Click();
            Assert.Equal(closed, card.ActualHeight);
        }
    }
}
