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
    public bool On { get; set; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public JsonElement? Sent { get; set; }
    /// 读不懂的记录原样留着。
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public JsonElement? Broken { get; set; }
}

/// 周额度提醒：只看这台电脑自己读到的额度，默认关闭。规则和理由见 docs/weekly-alerts.md，和 macOS 版相同。
public sealed class QuotaAlerts
{
    public enum Kind { TooFast, NearlyOut }

    /// 某个来源的那个周期，`ResetsAt` 跟着厂商的校正改。`Gap` 是比提醒的那一次重置晚多少，最多差 6 小时；记下以后不变。
    public sealed record Cycle(string WindowId, DateTimeOffset ResetsAt, TimeSpan Gap);

    /// 发出去的一条提醒，删掉来源也还在。`Source` 是提醒里写的来源，`ResetsAt` 是当时那一次重置，都不再改；`Sources` 是同一次重置的来源，包括后来才读到的。
    public sealed record Record(string Provider, [property: JsonConverter(typeof(JsonStringEnumConverter<Kind>))] Kind Kind, string Source, DateTimeOffset ResetsAt, Dictionary<string, Cycle> Sources)
    {
        /// 这一次重置可能写成的时间：当时的，和照各来源的校正推算到现在的。
        [JsonIgnore] public IEnumerable<DateTimeOffset> Resets => Sources.Values.Select(c => c.ResetsAt - c.Gap).Prepend(ResetsAt);
    }

    /// 要发的一条。`RunsOutAt` 是按本周期的平均速度，什么时候用完；来源有几个周额度时才有 `Pool`。
    public sealed record Alert(string Source, string Provider, Kind Kind, QuotaWindow Window, DateTimeOffset ResetsAt, DateTimeOffset RunsOutAt, string Name, Msg? Pool);

    static readonly TimeSpan together = TimeSpan.FromHours(6);
    const double Week = 7 * 86400;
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
    public bool IsOn => settings.On;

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

    /// `remaining`、`timeLeft`：读到额度的那一刻，剩余额度和剩余时间的百分比。
    public static Kind? KindOf(double remaining, double timeLeft)
    {
        if (timeLeft < 20) return null;
        if (remaining <= 10) return Kind.NearlyOut;
        // 周期刚开始、一点时间都没过，算不出速度。
        if (remaining >= 40 || timeLeft >= 100) return null;
        // 照本周期的平均速度，撑不过剩余时间的一半。
        return remaining * (100 - timeLeft) / (100 - remaining) < timeLeft / 2 ? Kind.TooFast : null;
    }

    /// 这一刻可以拿来判断的周额度。刷新失败的、不是这一轮读到的（刷新间隔最长 15 分钟）、读到的时间在将来的（时钟往回调过）、已经过了重置时间的，什么都不能从里面得出。
    static IEnumerable<QuotaWindow> Weekly(QuotaEntry entry, DateTimeOffset now) =>
        entry.State is { Error: null, Snapshot: { } snapshot } && now - snapshot.FetchedAt is var age && age >= TimeSpan.Zero && age <= TimeSpan.FromMinutes(16)
            ? snapshot.Windows.Where(w => w.IsWeekly && w.ResetsAt > now) : [];

    /// 现在要发哪些。同一厂商、同一次重置的只出一条，不管分在几个来源、几个额度池里：“快用完了”优先，同类里取剩得最少的。
    /// 一个来源也只出一条；说过的、合并掉的额度池不占这个名额。
    public static List<Alert> Pending(IReadOnlyList<QuotaEntry> entries, IReadOnlyList<Record> sent, DateTimeOffset now)
    {
        List<Alert> result = [];
        foreach (var alert in entries.SelectMany(e => Candidates(e, now)).OrderBy(a => a.Kind == Kind.NearlyOut ? 0 : 1).ThenBy(a => a.Window.Remaining))
        {
            // 说过“快用完了”，这个周期就不再说“用得太快”。
            var said = sent.Any(r => (r.Kind == Kind.NearlyOut || r.Kind == alert.Kind) && Covers(r, alert, entries, now));
            var merged = result.Any(a => a.Source == alert.Source || a.Provider == alert.Provider && Together(a.ResetsAt, alert.ResetsAt));
            if (!said && !merged) result.Add(alert);
        }
        return [.. entries.Select(e => result.Find(a => a.Source == e.Id)).OfType<Alert>()]; // 照额度来源的次序写
    }

    /// 这个来源里够条件的额度池，每个一条。
    static IEnumerable<Alert> Candidates(QuotaEntry entry, DateTimeOffset now)
    {
        foreach (var window in Weekly(entry, now))
        {
            // 速度按读到的那一刻算；还剩多少时间，按要发的这一刻算。
            var (reset, duration, snapshot, remaining) = (window.ResetsAt!.Value, window.DurationSeconds!.Value, entry.State.Snapshot!, window.Remaining);
            if ((reset - now).TotalSeconds * 100 / duration < 20) continue;
            var left = (reset - snapshot.FetchedAt).TotalSeconds;
            if (KindOf(remaining, left * 100 / duration) is not { } kind) continue;
            yield return new(entry.Id, entry.Source.Provider, kind, window, reset, snapshot.FetchedAt.AddSeconds(remaining * (duration - left) / (100 - remaining)),
                entry.Source.Title, snapshot.Windows.Count(w => w.IsWeekly) > 1 ? window.Pool : null);
        }
    }

    /// 两个窗口是不是同一次重置：多半是同一个账号加了两遍。不同账号的重置时间不一样，各提醒各的。
    static bool Together(DateTimeOffset a, DateTimeOffset b) => (a - b).Duration() <= together;

    /// 这条提醒说的是不是这个周期：同一次重置，或者提醒里写的就是这个来源，那个周期还没结束。
    static bool Covers(Record record, Alert alert, IReadOnlyList<QuotaEntry> entries, DateTimeOffset now)
    {
        if (record.Provider != alert.Provider) return false;
        if (record.Resets.Any(r => Together(r, alert.ResetsAt))) return true;
        if (record.Source != alert.Source || !record.Sources.TryGetValue(alert.Source, out var cycle)) return false;
        return CurrentReset(cycle, entries.First(e => e.Id == alert.Source), now) is { } current ? CycleProgress.SameCycle(cycle.ResetsAt, current, Week, now) : now < cycle.ResetsAt;
    }

    static DateTimeOffset? CurrentReset(Cycle cycle, QuotaEntry entry, DateTimeOffset now) => Weekly(entry, now).FirstOrDefault(w => w.Id == cycle.WindowId)?.ResetsAt;

    /// 同一个周期里校正过重置时间的，跟着改：一次次小的校正加起来，也不能当成换了周期。
    /// 后来才读到的来源，是同一次重置的也记进来，以后一样跟着改。过完的不留。
    static List<Record> Following(IReadOnlyList<Record> sent, IReadOnlyList<QuotaEntry> entries, DateTimeOffset now)
    {
        List<Record> result = [];
        foreach (var old in sent)
        {
            var record = old with { Sources = new(old.Sources) };
            foreach (var entry in entries)
                if (record.Sources.TryGetValue(entry.Id, out var cycle) && CurrentReset(cycle, entry, now) is { } current && CycleProgress.SameCycle(cycle.ResetsAt, current, Week, now))
                    record.Sources[entry.Id] = cycle with { ResetsAt = current };
            var resets = record.Resets.ToList();
            foreach (var entry in entries)
                if (entry.Source.Provider == record.Provider && !record.Sources.ContainsKey(entry.Id) && CycleOf(entry, resets, now) is { } late)
                    record.Sources[entry.Id] = late;
            if (record.ResetsAt > now || record.Sources.Values.Any(c => c.ResetsAt > now)) result.Add(record);
        }
        return result;
    }

    /// 这个来源里和 `resets` 之一是同一次重置的周额度，取最接近的。
    static Cycle? CycleOf(QuotaEntry entry, List<DateTimeOffset> resets, DateTimeOffset now) =>
        Weekly(entry, now).SelectMany(w => resets.Where(r => Together(r, w.ResetsAt!.Value)).Select(r => new Cycle(w.Id, w.ResetsAt!.Value, w.ResetsAt.Value - r))).MinBy(c => c.Gap.Duration());

    /// 发出去以后要记下的。合并进来的来源一起记，以后删掉哪一个都不会重发。
    static Record RecordOf(Alert alert, IReadOnlyList<QuotaEntry> entries, DateTimeOffset now) =>
        Following([new(alert.Provider, alert.Kind, alert.Source, alert.ResetsAt, new() { [alert.Source] = new(alert.Window.Id, alert.ResetsAt, TimeSpan.Zero) })], entries, now)[0]; // 还没到重置时间，不会被去掉

    /// 星期和钟点按统计时区写。
    public static string Text(Alert alert)
    {
        string Weekday(DateTimeOffset at) => at.Wall().ToString(I18n.Language.StartsWith("zh") ? "ddd" : "dddd", I18n.Culture);
        var name = alert.Pool is { } pool ? $"{alert.Name} · {pool.Text}" : alert.Name;
        var (percent, reset) = ((int)Math.Round(alert.Window.Remaining, MidpointRounding.AwayFromZero), Weekday(alert.ResetsAt));
        return alert.Kind == Kind.NearlyOut
            ? I18n.t("alerts.nearlyOut", ("name", name), ("percent", percent), ("reset", $"{reset} {alert.ResetsAt.Wall():HH':'mm}"))
            : I18n.t("alerts.tooFast", ("name", name), ("percent", percent), ("empty", Weekday(alert.RunsOutAt)), ("reset", reset));
    }

    // MARK: 发送

    /// 第一次打开时才向系统登记。
    public async Task Set(bool on)
    {
        settings.On = on;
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
        if (!IsOn) return false;
        var before = IsDenied;
        try { IsDenied = !notifier.IsAllowed; } catch (System.Runtime.InteropServices.COMException) { }
        return IsDenied != before;
    }

    /// 每轮额度刷新之后调用。同时满足的合成一条通知；发出去了才记下来。`clock` 只有测试会换。
    public async Task Check(Func<DateTimeOffset>? clock = null)
    {
        clock ??= () => DateTimeOffset.Now;
        if (!IsOn || checking || Look(clock()).Alerts.Count == 0) return;
        checking = true;
        try
        {
            var before = (IsDenied, Problem);
            if (await Deliver(clock) is { } records) Remember([.. sent, .. records]);
            else if ((IsDenied, Problem) != before) save();
        }
        finally { checking = false; }
    }

    /// 返回要记下的；没发就是空。
    async Task<List<Record>?> Deliver(Func<DateTimeOffset> clock)
    {
        try
        {
            UpdatePermission();
            // 问系统期间额度和时间也在变，用户也可能关掉了提醒：照现在的重新算。
            var now = clock();
            var (current, alerts) = Look(now);
            if (!IsOn || IsDenied || alerts.Count == 0) return null;
            await notifier.Send(I18n.t("alerts.title"), string.Join("\n", alerts.Select(Text)));
            Problem = null;
            return [.. alerts.Select(a => RecordOf(a, current, now))];
        }
        catch (Exception e) // 系统通知可能抛出各种错误，都算没发出去，下一轮再试
        {
            Problem = Msg.Of("settings.alerts.failed", ("reason", Msg.From(e)));
            return null;
        }
    }

    (List<QuotaEntry> Entries, List<Alert> Alerts) Look(DateTimeOffset now)
    {
        List<QuotaEntry> current = [.. entries()];
        var followed = Following(sent, current, now);
        if (JsonSerializer.Serialize(followed) != JsonSerializer.Serialize(sent)) Remember(followed);
        return (current, Pending(current, sent, now));
    }

    void Remember(List<Record> records)
    {
        sent = records;
        settings.Sent = JsonSerializer.SerializeToElement(records);
        save();
    }
}
