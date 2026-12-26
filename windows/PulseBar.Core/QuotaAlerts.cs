using System.Text.Json;
using System.Text.Json.Serialization;

namespace PulseBar;

/// 发系统通知。测试和演示里换成假的。
public interface INotifier
{
    bool IsAllowed { get; }
    /// 打开提醒时调用：向系统登记，返回允不允许发。
    bool Register();
    Task Send(string title, string body);
}

/// 提醒的开关和发过的记录，存在 settings.json。记录单独解析：它坏了不能连累别的设置。
public sealed class AlertSettings
{
    /// 周额度提醒。
    public bool On { get; set; }
    /// 5 小时额度提醒。
    public bool FiveHourOn { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public JsonElement? Sent { get; set; }
    /// 读不懂的记录原样留着。
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public JsonElement? Broken { get; set; }
}

/// 周额度和 5 小时额度的提醒：只看这台电脑自己读到的额度，各有开关，默认关闭。规则和理由见 docs/weekly-alerts.md，和 macOS 版相同。
public sealed class QuotaAlerts
{
    /// 前两种是周额度的，`FiveHour` 是 5 小时额度快用完了。
    public enum Kind { TooFast, NearlyOut, FiveHour }
    /// 提醒哪一种窗口。两种各算各的：互不合并，也不互相挡。
    public enum Period { Weekly, FiveHour }

    static Period PeriodOf(Kind kind) => kind == Kind.FiveHour ? Period.FiveHour : Period.Weekly;
    static double Seconds(Period period) => period == Period.Weekly ? 7 * 86400 : 5 * 3600;
    static bool Includes(Period period, QuotaWindow window) => period == Period.Weekly ? window.IsWeekly : window.IsFiveHour;

    /// 某个来源的那个周期，`ResetsAt` 跟着厂商的校正改。`Gap` 是比提醒的那一次重置晚多少，不超过 `Together` 的范围；记下以后不变。
    public sealed record Cycle(string WindowId, DateTimeOffset ResetsAt, TimeSpan Gap);

    /// 发出去的一条提醒，删掉来源也还在。`Source` 是提醒里写的来源，`ResetsAt` 是当时那一次重置，都不再改；`Sources` 是同一次重置的来源，包括后来才读到的。
    public sealed record Record(string Provider, [property: JsonConverter(typeof(JsonStringEnumConverter<Kind>))] Kind Kind, string Source, DateTimeOffset ResetsAt, Dictionary<string, Cycle> Sources)
    {
        /// 提醒里写的来源是哪个账号；读不到时为空。
        public string? Account { get; init; }
        /// 这一次重置可能写成的时间：当时的，和照各来源的校正推算到现在的。
        [JsonIgnore] public IEnumerable<DateTimeOffset> Resets => Sources.Values.Select(c => c.ResetsAt - c.Gap).Prepend(ResetsAt);
    }

    /// 要发的一条。`RunsOutAt` 是按本周期的平均速度，什么时候用完；来源有几个同种窗口时才有 `Pool`。
    public sealed record Alert(string Source, string Provider, string? Account, Kind Kind, QuotaWindow Window, DateTimeOffset ResetsAt, DateTimeOffset RunsOutAt, string Name, Msg? Pool);

    static readonly JsonSerializerOptions strict = new() { RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true };

    readonly AlertSettings settings;
    readonly INotifier notifier;
    readonly Action save;
    readonly Func<IEnumerable<QuotaEntry>> entries;
    List<Record> sent;
    bool checking;

    /// 系统不允许 PulseBar 发通知，提醒发不出去。
    public bool IsDenied { get; private set; }
    /// 上次没发出去的原因（下次巡检会再试），或者提醒记录读不出来。
    public Msg? Problem { get; private set; }
    public bool IsOn(Period period) => period == Period.Weekly ? settings.On : settings.FiveHourOn;
    public bool IsAnyOn => settings.On || settings.FiveHourOn;

    /// `save` 在开关、记录或提示变了以后调用。
    public QuotaAlerts(AlertSettings settings, INotifier notifier, Func<IEnumerable<QuotaEntry>> entries, Action save)
    {
        (this.settings, this.notifier, this.entries, this.save) = (settings, notifier, entries, save);
        try
        {
            sent = settings.Sent?.Deserialize<List<Record>>(strict) ?? [];
            if (sent.Any(r => r is null || r.Sources.ContainsValue(null!))) throw new JsonException();
        }
        catch (JsonException)
        {
            // 损坏，或者是别的版本写的。原样留一份，重新开始记；这个周期里说过的可能再说一次，在设置里写明。
            (settings.Broken, settings.Sent, sent, Problem) = (settings.Sent, null, [], Msg.Of("settings.alerts.recordLost"));
            save();
        }
    }

    // MARK: 规则

    /// 周额度。`remaining`、`timeLeft`：读到额度的那一刻，剩余额度和剩余时间的百分比。
    public static Kind? KindOf(double remaining, double timeLeft)
    {
        if (timeLeft < 20) return null;
        if (remaining <= 10) return Kind.NearlyOut;
        // 周期刚开始、一点时间都没过，算不出速度。
        if (remaining >= 40 || timeLeft >= 100) return null;
        // 照本周期的平均速度，撑不过剩余时间的一半。
        return remaining * (100 - timeLeft) / (100 - remaining) < timeLeft / 2 ? Kind.TooFast : null;
    }

    /// 这一刻可以拿来判断的窗口。刷新失败的、不是这一轮读到的（刷新间隔最长 15 分钟）、读到的时间在将来的（时钟往回调过）、已经过了重置时间的，什么都不能从里面得出。
    static IEnumerable<QuotaWindow> Usable(Period period, QuotaEntry entry, DateTimeOffset now) =>
        entry.State is { Error: null, Snapshot: { } snapshot } && now - snapshot.FetchedAt is var age && age >= TimeSpan.Zero && age <= TimeSpan.FromMinutes(16)
            ? snapshot.Windows.Where(w => Includes(period, w) && w.ResetsAt > now) : [];

    /// 来源登录的是哪个账号。填 key 的厂商，标识是从 key 算的，不同的 key 可能属于同一个账号，不能拿来区分。
    static string? AccountOf(QuotaEntry entry) => entry.Source.Info.Key is null ? entry.State.Snapshot?.AccountKey : null;

    /// 两边都读得到账号，而且不同。有一边读不到就不知道，仍按重置时间判断。
    static bool AreDifferent(string? a, string? b) => a is not null && b is not null && a != b;

    /// 现在要发哪些。同一厂商、同一次重置的只出一条（已知是不同账号的除外），不管分在几个来源、几个额度池里：“快用完了”优先，同类里取剩得最少的。
    /// 一个来源也只出一条；说过的、合并掉的额度池不占这个名额。
    public static List<Alert> Pending(IReadOnlyList<QuotaEntry> entries, Period period, IReadOnlyList<Record> sent, DateTimeOffset now)
    {
        List<Alert> result = [];
        var mine = sent.Where(r => PeriodOf(r.Kind) == period).ToList();
        foreach (var alert in entries.SelectMany(e => Candidates(period, e, now)).OrderBy(a => a.Kind == Kind.TooFast ? 1 : 0).ThenBy(a => a.Window.Remaining))
        {
            // 说过“快用完了”，这个周期就不再说“用得太快”。
            var said = mine.Any(r => (r.Kind != Kind.TooFast || alert.Kind == Kind.TooFast) && Covers(r, alert, entries, now));
            var merged = result.Any(a => a.Source == alert.Source || a.Provider == alert.Provider && !AreDifferent(a.Account, alert.Account) && Together(period, a.ResetsAt, alert.ResetsAt));
            if (!said && !merged) result.Add(alert);
        }
        return [.. entries.Select(e => result.Find(a => a.Source == e.Id)).OfType<Alert>()]; // 照额度来源的次序写
    }

    /// 这个来源里够条件的额度池，每个一条。
    static IEnumerable<Alert> Candidates(Period period, QuotaEntry entry, DateTimeOffset now)
    {
        foreach (var window in Usable(period, entry, now))
        {
            // 速度按读到的那一刻算；还剩多少时间，按要发的这一刻算。
            var (reset, duration, snapshot, remaining) = (window.ResetsAt!.Value, window.DurationSeconds!.Value, entry.State.Snapshot!, window.Remaining);
            var (left, leftNow) = ((reset - snapshot.FetchedAt).TotalSeconds, (reset - now).TotalSeconds);
            var found = period == Period.Weekly ? (leftNow * 100 / duration >= 20 ? KindOf(remaining, left * 100 / duration) : null) : leftNow >= 3600 && remaining <= 10 ? Kind.FiveHour : (Kind?)null;
            if (found is not { } kind) continue;
            yield return new(entry.Id, entry.Source.Provider, AccountOf(entry), kind, window, reset, snapshot.FetchedAt.AddSeconds(remaining * (duration - left) / (100 - remaining)),
                entry.Source.Title, snapshot.Windows.Count(w => Includes(period, w)) > 1 ? window.Pool : null);
        }
    }

    /// 两个窗口是不是同一次重置：周额度相差 6 小时以内，5 小时额度 20 分钟以内。多半是同一个账号加了两遍。
    static bool Together(Period period, DateTimeOffset a, DateTimeOffset b) => (a - b).Duration() <= CycleProgress.Tolerance(Seconds(period));

    /// 这条提醒说的是不是这个周期：同一次重置，或者提醒里写的就是这个来源，那个周期还没结束。
    static bool Covers(Record record, Alert alert, IReadOnlyList<QuotaEntry> entries, DateTimeOffset now)
    {
        if (record.Provider != alert.Provider || AreDifferent(record.Account, alert.Account)) return false;
        var period = PeriodOf(record.Kind);
        if (record.Resets.Any(r => Together(period, r, alert.ResetsAt))) return true;
        if (record.Source != alert.Source || !record.Sources.TryGetValue(alert.Source, out var cycle)) return false;
        return CurrentReset(period, cycle, entries.First(e => e.Id == alert.Source), now) is { } current ? CycleProgress.SameCycle(cycle.ResetsAt, current, Seconds(period), now) : now < cycle.ResetsAt;
    }

    static DateTimeOffset? CurrentReset(Period period, Cycle cycle, QuotaEntry entry, DateTimeOffset now) => Usable(period, entry, now).FirstOrDefault(w => w.Id == cycle.WindowId)?.ResetsAt;

    /// 同一个周期里校正过重置时间的，跟着改：一次次小的校正加起来，也不能当成换了周期。
    /// 后来才读到的来源，是同一次重置的也记进来，以后一样跟着改。过完的不留。
    static List<Record> Following(IReadOnlyList<Record> sent, IReadOnlyList<QuotaEntry> all, DateTimeOffset now)
    {
        List<Record> result = [];
        foreach (var old in sent)
        {
            var record = old with { Sources = new(old.Sources) };
            var period = PeriodOf(record.Kind);
            var entries = all.Where(e => !AreDifferent(record.Account, AccountOf(e))).ToList();
            foreach (var entry in entries)
                if (record.Sources.TryGetValue(entry.Id, out var cycle) && CurrentReset(period, cycle, entry, now) is { } current && CycleProgress.SameCycle(cycle.ResetsAt, current, Seconds(period), now))
                    record.Sources[entry.Id] = cycle with { ResetsAt = current };
            var resets = record.Resets.ToList();
            foreach (var entry in entries)
                if (entry.Source.Provider == record.Provider && !record.Sources.ContainsKey(entry.Id) && CycleOf(period, entry, resets, now) is { } late)
                    record.Sources[entry.Id] = late;
            if (record.ResetsAt > now || record.Sources.Values.Any(c => c.ResetsAt > now)) result.Add(record);
        }
        return result;
    }

    /// 这个来源里和 `resets` 之一是同一次重置的窗口，取最接近的。
    static Cycle? CycleOf(Period period, QuotaEntry entry, List<DateTimeOffset> resets, DateTimeOffset now) =>
        Usable(period, entry, now).SelectMany(w => resets.Where(r => Together(period, r, w.ResetsAt!.Value)).Select(r => new Cycle(w.Id, w.ResetsAt!.Value, w.ResetsAt.Value - r))).MinBy(c => c.Gap.Duration());

    /// 发出去以后要记下的。合并进来的来源一起记，以后删掉哪一个都不会重发。
    static Record RecordOf(Alert alert, IReadOnlyList<QuotaEntry> entries, DateTimeOffset now) =>
        Following([new(alert.Provider, alert.Kind, alert.Source, alert.ResetsAt, new() { [alert.Source] = new(alert.Window.Id, alert.ResetsAt, TimeSpan.Zero) }) { Account = alert.Account }], entries, now)[0]; // 还没到重置时间，不会被去掉

    /// 星期和钟点按统计时区写。
    public static string Text(Alert alert)
    {
        string Weekday(DateTimeOffset at) => at.Wall().ToString(I18n.Language.StartsWith("zh") ? "ddd" : "dddd", I18n.Culture);
        var name = alert.Pool is { } pool ? $"{alert.Name} · {pool.Text}" : alert.Name;
        var (percent, reset) = ((int)Math.Round(alert.Window.Remaining, MidpointRounding.AwayFromZero), Weekday(alert.ResetsAt));
        var time = alert.ResetsAt.Wall().ToString("HH':'mm");
        return alert.Kind switch
        {
            Kind.NearlyOut => I18n.t("alerts.nearlyOut", ("name", name), ("percent", percent), ("reset", $"{reset} {time}")),
            Kind.FiveHour => I18n.t("alerts.fiveHour", ("name", name), ("percent", percent), ("reset", time)),
            _ => I18n.t("alerts.tooFast", ("name", name), ("percent", percent), ("empty", Weekday(alert.RunsOutAt)), ("reset", reset)),
        };
    }

    public static string Title(IReadOnlyList<Alert> alerts)
    {
        var periods = alerts.Select(a => PeriodOf(a.Kind)).Distinct().ToList();
        return I18n.t(periods.Count > 1 ? "alerts.mixedTitle" : periods[0] == Period.FiveHour ? "alerts.fiveHourTitle" : "alerts.title");
    }

    // MARK: 发送

    /// 第一次打开时才向系统登记。
    public async Task Set(Period period, bool on)
    {
        if (period == Period.Weekly) settings.On = on; else settings.FiveHourOn = on;
        save();
        if (!on) return;
        try { (IsDenied, Problem) = (!notifier.Register(), null); }
        catch (Exception e) { (IsDenied, Problem) = (false, Msg.Of("settings.alerts.failed", ("reason", Msg.From(e)))); }
        save();
        await Check();
    }

    /// 用户可能在系统设置里改过。返回变没变。问不出来就不改，真发不出去时发送那一步会报错。
    public bool UpdatePermission()
    {
        if (!IsAnyOn) return false;
        var before = IsDenied;
        try { IsDenied = !notifier.IsAllowed; } catch (System.Runtime.InteropServices.COMException) { }
        return IsDenied != before;
    }

    /// 每轮额度刷新之后调用。同时满足的合成一条通知；发出去了才记下来。返回发出去的。`clock` 只有测试会换。
    public async Task<List<Alert>> Check(Func<DateTimeOffset>? clock = null)
    {
        clock ??= () => DateTimeOffset.Now;
        if (!IsAnyOn || checking || Look(clock()).Alerts.Count == 0) return [];
        checking = true;
        try
        {
            var before = (IsDenied, Problem);
            var (alerts, records) = await Deliver(clock);
            if (alerts.Count > 0) Remember([.. sent, .. records]);
            else if ((IsDenied, Problem) != before) save();
            return alerts;
        }
        finally { checking = false; }
    }

    /// 返回发出去的和要记下的；没发就都是空。
    async Task<(List<Alert> Alerts, List<Record> Records)> Deliver(Func<DateTimeOffset> clock)
    {
        try
        {
            UpdatePermission();
            // 问系统期间额度和时间也在变，用户也可能关掉了提醒：照现在的重新算。
            var now = clock();
            var (current, alerts) = Look(now);
            if (IsDenied || alerts.Count == 0) return ([], []);
            await notifier.Send(Title(alerts), string.Join("\n", alerts.Select(Text)));
            Problem = null;
            return (alerts, [.. alerts.Select(a => RecordOf(a, current, now))]);
        }
        catch (Exception e) // 系统通知可能抛出各种错误，都算没发出去，下一轮再试
        {
            Problem = Msg.Of("settings.alerts.failed", ("reason", Msg.From(e)));
            return ([], []);
        }
    }

    (List<QuotaEntry> Entries, List<Alert> Alerts) Look(DateTimeOffset now)
    {
        List<QuotaEntry> current = [.. entries()];
        var followed = Following(sent, current, now);
        if (JsonSerializer.Serialize(followed) != JsonSerializer.Serialize(sent)) Remember(followed);
        return (current, [.. Enum.GetValues<Period>().Where(IsOn).SelectMany(p => Pending(current, p, sent, now))]); // 先写周额度，再写 5 小时额度
    }

    void Remember(List<Record> records)
    {
        sent = records;
        settings.Sent = JsonSerializer.SerializeToElement(records);
        save();
    }
}
