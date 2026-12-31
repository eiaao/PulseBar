using System.Globalization;

namespace PulseBar;

/// 固定在信息条上的一个窗口，存在 settings.json，只在本机。`Source` 是来源编号，和 `MergedQuota.Accounts` 里的一样；
/// `Account` 是固定时它登录的账号，那时还没读到的，以后第一次读到时补记；`Title` 是最近一次的名字，来源没了时用它说明是哪个。
public sealed record QuotaPin(string Source, string Window, Msg Label, double? Duration, string? Account, string Provider, string Title)
{
    static bool SameLength(double? a, double? b) => a is not { } x || b is not { } y || Math.Abs(x - y) <= Math.Max(x, y) * 0.1; // 接口给的起止时间会差几分钟，一个月有 28 到 31 天

    /// 这张卡里来源自己登录的账号；不是这张卡里的来源时返回 false。
    static bool Belongs(QuotaEntry entry, string source, out string? account)
    {
        if (entry.Merged is { } merged) return merged.Accounts.TryGetValue(source, out account);
        account = entry.State.Snapshot?.AccountKey;
        return entry.Id == source;
    }

    public QuotaEntry? Entry(IEnumerable<QuotaEntry> entries) => entries.FirstOrDefault(e => Belongs(e, Source, out _));

    /// 填 key 的标识是从 key 算的，换 key 不等于换账号；有一边读不到也不能说换了。
    public bool AccountChanged(QuotaEntry entry) => entry.Source.Info.Key is null && Belongs(entry, Source, out var now) && Account is not null && now is not null && now != Account;

    /// 固定的是这些窗口里的哪个。编号还在、长短也没变就是它；否则名称、长短都相同的只有一个时认作同一个，不拿别的顶替。
    public QuotaWindow? Find(IReadOnlyList<QuotaWindow> windows)
    {
        if (windows.FirstOrDefault(w => w.Id == Window) is { } same && SameLength(same.DurationSeconds, Duration)) return same;
        List<QuotaWindow> alike = [.. windows.Where(w => w.Id != Window && w.Label.Encoded == Label.Encoded && SameLength(w.DurationSeconds, Duration))];
        return alike.Count == 1 ? alike[0] : null;
    }

    public static QuotaPin Of(QuotaEntry entry, QuotaWindow window) => new(entry.Id, window.Id, window.Label, window.DurationSeconds,
        Belongs(entry, entry.Id, out var account) ? account : null, entry.Source.Provider, entry.Title);

    /// 固定这个窗口；已经固定了就取消。
    public static List<QuotaPin> Toggled(IReadOnlyList<QuotaPin> pins, QuotaEntry entry, QuotaWindow window) =>
        Pinned(pins, entry, window) is { } known ? [.. pins.Where(p => p != known)] : [.. pins, Of(entry, window)];

    public static QuotaPin? Pinned(IReadOnlyList<QuotaPin> pins, QuotaEntry entry, QuotaWindow window) =>
        pins.FirstOrDefault(p => Belongs(entry, p.Source, out _) && !p.AccountChanged(entry) && p.Find(entry.State.Snapshot?.Windows ?? [])?.Id == window.Id);

    /// 补记账号，跟上最近的名字。没有变化时返回原来的那个。
    public QuotaPin Updated(IEnumerable<QuotaEntry> entries)
    {
        if (Entry(entries) is not { } entry || !Belongs(entry, Source, out var account)) return this;
        return Account is null && account is not null || Title != entry.Title ? this with { Account = Account ?? account, Title = entry.Title } : this;
    }
}

/// 固定的窗口现在给不出数的原因；给得出时为空。`Unread`：来源还在，但一次都没读到过。
public enum PinProblem { Removed, AccountChanged, WindowMissing, Unread }

/// 信息条上“环 + 百分比”的一格。`Entry` 为空表示固定的来源已经没有了；`Window` 为空时写不出数，原因在 `Problem`。
public sealed record QuotaSlot(QuotaEntry? Entry, QuotaWindow? Window, QuotaPin? Pin = null, PinProblem? Problem = null)
{
    public string Provider => Entry?.Source.Provider ?? Pin!.Provider;
    public string Title => Entry?.Title ?? Pin!.Title;
    public Msg Label => Window?.Label ?? Pin!.Label;
    /// 待刷新的不写旧数，也不猜是满的。
    public double? Remaining => Window is { Reading: not ReadingState.Awaiting } w ? w.Remaining : null;
    public bool IsCurrent => Window?.Reading == ReadingState.Current;
}

/// 信息条的额度位放谁，规则见 docs/status-bar-quota.md。依次是：固定的、有现在的值的、其余的。
public sealed class QuotaSlots
{
    readonly List<List<QuotaSlot>> groups;

    /// `entries`：参加显示的卡片；固定的来源从 `all` 里找，默认和 `entries` 相同。
    public QuotaSlots(IReadOnlyList<QuotaEntry> entries, IReadOnlyList<QuotaPin> pins, DateTimeOffset now, IReadOnlyList<QuotaEntry>? all = null)
    {
        all ??= entries;
        List<QuotaSlot> pinned = [.. pins.Select(p => Of(p, p.Entry(all), now))];
        // 固定过窗口的来源不再自动占一格，给不出数时也一样。
        var taken = pins.Select(p => p.Entry(all)?.Id).ToHashSet();
        List<QuotaSlot> automatic = [.. entries.Where(e => !taken.Contains(e.Id)).Select(e => new QuotaSlot(e, e.Tightest(now))).Where(s => s.Window is not null).OrderBy(s => QuotaReadings.Rank(s.Window))];
        groups = [pinned, [.. automatic.Where(s => s.IsCurrent)], [.. automatic.Where(s => !s.IsCurrent)]];
    }

    static QuotaSlot Of(QuotaPin pin, QuotaEntry? entry, DateTimeOffset now)
    {
        if (entry is null) return new(null, null, pin, PinProblem.Removed);
        if (pin.AccountChanged(entry)) return new(entry, null, pin, PinProblem.AccountChanged);
        if (entry.State.Snapshot is null) return new(entry, null, pin, PinProblem.Unread);
        return pin.Find(entry.Readings(now)) is { } window ? new(entry, window, pin) : new(entry, null, pin, PinProblem.WindowMissing);
    }

    public IEnumerable<QuotaSlot> All => groups.SelectMany(g => g);
    public int Pinned => groups[0].Count;

    /// 固定的那一格在百分比下面写什么：窗口的短名；同一家另有一个固定了同名的窗口时，前面加上来源名，最多 8 个字。不是固定的为空。
    public string? Caption(QuotaSlot slot)
    {
        if (slot.Pin is null) return null;
        var window = slot.Label.Short.Text;
        var alike = groups[0].Where(s => s.Provider == slot.Provider && s.Label.Short.Text == window).ToList();
        if (alike.Count == 1) return window;
        static string Cut(string text) => new StringInfo(text) is { LengthInTextElements: > 8 } s ? s.SubstringByTextElements(0, 8).TrimEnd() : text;
        static string? Device(QuotaSlot s) => s.Entry is { IsRemote: true, Merged: { } merged } ? Cut(merged.Devices[0].Title) : null;
        var name = Cut(slot.Title);
        if (alike.Count(s => Cut(s.Title) == name) > 1)
        {
            var title = new StringInfo(slot.Title);
            name = Device(slot) is { } device && alike.Count(s => Device(s) == device) == 1 ? device
                : title.LengthInTextElements <= 8 ? slot.Title : $"{title.SubstringByTextElements(0, 4)}…{title.SubstringByTextElements(title.LengthInTextElements - 3)}";
        }
        return $"{name} {window}";
    }

    /// 第一个放不下的组和留给它的位置：打开了轮换就只在它里面轮换。都放得下时为空。
    public (int Count, int Room)? Overflow(int slots)
    {
        foreach (var group in groups)
        {
            if (group.Count > slots) return slots > 0 ? (group.Count, slots) : null;
            slots -= group.Count;
        }
        return null;
    }

    /// 放得下的组全部放上；第一个放不下的从第 `turn` 个起取，末尾不够就从头补齐，它后面的组不显示。
    public List<QuotaSlot> Shown(int slots, int turn = 0)
    {
        List<QuotaSlot> shown = [];
        foreach (var group in groups)
        {
            var room = slots - shown.Count;
            if (group.Count > room) { shown.AddRange(Enumerable.Range(0, room).Select(i => group[(turn + i) % group.Count])); break; }
            shown.AddRange(group);
        }
        return shown;
    }
}
