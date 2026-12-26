using static PulseBar.TestTools;

namespace PulseBar;

/// 第三批填 key 的来源。样例和 macOS 版的 ProviderParsingTests 相同，出处写在那边。
public sealed class ApiProviderTests : ChineseTests
{
    static string Values(ProviderSnapshot s) => string.Join("|", s.Balances.Select(b => b.Value.Text));
    static string Amounts(ProviderSnapshot s) => string.Join("|", s.Amounts.Select(a => $"{a.Currency}:{a.Kind}:{a.Value}"));
    static string Kinds(ProviderSnapshot s) => string.Join("|", s.Windows.Select(w => w.IsFiveHour ? "5h" : w.IsWeekly ? "week" : "-"));

    [Fact] public void Mistral()
    {
        var s = KeyProviders.ReadMistral(J("""
            {"vibe_budget":{"usage_percentage":42.5,"initial_budget":300.0,"reset_at":"2027-02-01T00:00:00Z","windows":[
               {"name":"month","usage_percentage":42.5,"resets_at":"2027-02-01T00:00:00Z"},{"name":"week","usage_percentage":"70","resets_at":"2027-01-20T09:00:00Z"},
               {"name":"5h","usage_percentage":0.0,"resets_at":null},{"name":"day","usage_percentage":10.0,"resets_at":null}]},
             "api_budget":{"initial_budget":"300","reset_at":"2027-02-01T00:00:00Z","usage_percentage":"3.5"}}
            """), now);
        Eq("窗口", s.Windows.Select(w => $"{w.Id} {w.Label} {w.UsedPercent}"), new[] { "vibe-month Vibe 每月 42.5", "vibe-week Vibe 每周 70", "vibe-5h Vibe 5 小时 0", "vibe-day Vibe day 额度 10", "api-month API 每月 3.5" });
        Eq("提醒和重置", (Kinds(s), s.Windows[2].ResetsAt, s.Windows[4].ResetsAt), ("-|week|5h|-|-", (DateTimeOffset?)null, Iso("2027-02-01T00:00:00Z")));
        // 套餐里没有的额度也写 0%，不能画成满额；只有一份额度时不用写是哪份。
        s = KeyProviders.ReadMistral(J("""{"vibe_budget":{"usage_percentage":42.5,"included":true,"reset_at":"2027-02-01T00:00:00Z"},"api_budget":{"usage_percentage":0,"initial_budget":0,"reset_at":null}}"""), now);
        Eq("只有一份", s.Windows.Select(w => $"{w.Id} {w.Label}"), new[] { "vibe-month 每月" });
        Throws("不含额度", () => KeyProviders.ReadMistral(J("""{"vibe_budget":{"usage_percentage":0,"included":false,"initial_budget":300},"api_budget":null}"""), now), I18n.t("provider.mistral.noAllowance"));
    }
}
