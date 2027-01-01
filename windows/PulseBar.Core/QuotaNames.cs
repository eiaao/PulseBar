namespace PulseBar;

/// 给过的编号，存在 settings.json，只在本机：卡的编号 → 第几个；`Last`：每个名字给到第几个了，删掉的也不再给别人。
public sealed class QuotaNumbers
{
    public Dictionary<string, int> Given { get; set; } = [];
    public Dictionary<string, int> Last { get; set; } = [];
}

/// 重名的来源怎么称呼，规则见 docs/status-bar-quota.md 第五节。
public static class QuotaNames
{
    /// 每张卡的称呼，没有两个一样的。`entries` 按添加的先后排。新给了编号时返回 true，调用方要存下来。
    public static bool Resolve(IReadOnlyList<QuotaEntry> entries, QuotaNumbers numbers, out Dictionary<string, string> names)
    {
        static bool Named(QuotaEntry e) => !string.IsNullOrEmpty(e.Source.Nickname);
        names = [];
        // 不重名的，和重名里唯一一个用户起过名字的，都直接用；其余只在别的电脑上的先加电脑名。
        Dictionary<string, string> wanted = [];
        foreach (var group in entries.GroupBy(e => e.Source.Title))
            foreach (var e in group)
                if (group.Count() == 1 || Named(e) && group.Count(Named) == 1) names[e.Id] = e.Source.Title;
                else wanted[e.Id] = e.IsRemote ? $"{e.Source.Title} · {e.Merged!.Devices[0].Title}" : e.Source.Title;
        var fixedNames = names.Values.ToHashSet();
        foreach (var group in entries.Where(e => wanted.ContainsKey(e.Id)).GroupBy(e => wanted[e.Id]).ToList())
            if (group.Count() == 1 && fixedNames.Add(group.Key)) { names[group.First().Id] = group.Key; wanted.Remove(group.First().Id); }

        var changed = false;
        foreach (var e in entries.Where(e => wanted.ContainsKey(e.Id)))
        {
            var name = wanted[e.Id];
            var number = numbers.Given.GetValueOrDefault(e.Id);
            // 用户起的名字不动，撞上的换成下一个没用过的。
            while (number == 0 || !fixedNames.Add($"{name} {number}"))
            {
                numbers.Last[name] = numbers.Given[e.Id] = number = numbers.Last.GetValueOrDefault(name) + 1;
                changed = true;
            }
            names[e.Id] = $"{name} {number}";
        }
        return changed;
    }
}
