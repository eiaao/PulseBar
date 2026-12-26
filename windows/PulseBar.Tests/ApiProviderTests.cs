using System.Globalization;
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

    static ProviderSnapshot XAI(string total, string used, string owed = "0") => KeyProviders.ReadXAI(J($$$"""{"changes":[],"total":{"val":"{{{total}}}"}}"""),
        J($$$"""{"coreInvoice":{"lines":[],"prepaidCredits":{"val":"-4500"},"prepaidCreditsUsed":{"val":"{{{used}}}"},"amountAfterVat":"{{{owed}}}"},"effectiveSpendingLimit":"20000"}"""), now);

    /// 金额的符号是反的，单位是美分；这个月花掉的还没从余额里扣。
    [Fact] public void XAIBalance()
    {
        var s = XAI("-1000", "-250");
        Eq("余额", (Values(s), s.Balances[0].Detail!.Text, Amounts(s)), ("$7.50", "账面 $10.00 · 本月已用、还没入账 $2.50", "USD:topped_up:7.5"));
        // 预付用完后的花费月底另付，不从余额里扣。
        Eq("另付", Values(XAI("-1000", "-1000", "321")), "$0.00|$3.21");
        Eq("团队", KeyProviders.ReadXAITeam(J("""{"scope":"SCOPE_TEAM","scopeId":"65C1E471-205f-4566-9c5a-07198badf4ce"}""")), "65c1e471-205f-4566-9c5a-07198badf4ce");
        Throws("组织的 key", () => KeyProviders.ReadXAITeam(J("""{"scope":"SCOPE_ORGANIZATION","scopeId":"65c1e471-205f-4566-9c5a-07198badf4ce"}""")), I18n.t("provider.xai.organizationKey"));
    }

    [Fact] public void Sakana()
    {
        var s = KeyProviders.ReadSakana(J("""
            {"billing_mode":"subscription","plan":null,"window_seconds":18000,"window_usage":{"usage_percent":10.5,"reset_at":"2027-01-15T10:43:32Z"},
             "weekly_usage":{"usage_percent":13.25,"reset_at":"2027-01-18T00:00:00Z"},"pay_as_you_go":{"available_amount_micro_usd":-2510000}}
            """), now);
        Eq("窗口", (Kinds(s), string.Join("|", s.Windows.Select(w => w.UsedPercent)), s.Windows[0].ResetsAt), ("5h|week", "10.5|13.25", Iso("2027-01-15T10:43:32Z")));
        Eq("欠费", (Values(s), Amounts(s)), ("-$2.51", "USD:topped_up:-2.51"));
        // 没有订阅的也会带着窗口数据：按量付费只看余额，后付费和不认识的什么都不显示。
        ProviderSnapshot Mode(string mode) => KeyProviders.ReadSakana(J($$$"""{"billing_mode":"{{{mode}}}","window_seconds":18000,"window_usage":{"usage_percent":40},"weekly_usage":{"usage_percent":50},"pay_as_you_go":{"available_amount_micro_usd":12345678}}"""), now);
        Eq("先订阅后按量", Mode("subscription_then_payasyougo").Windows.Count, 2);
        Eq("按量付费", (Mode("payasyougo").Windows.Count, Values(Mode("payasyougo"))), (0, "$12.35"));
        foreach (var mode in new[] { "postpaid_invoice", "something_new" }) Throws(mode, () => Mode(mode), I18n.t("provider.sakana.otherBilling", ("mode", mode)));
        Throws("什么都没给", () => KeyProviders.ReadSakana(J("""{"window_usage":null,"weekly_usage":null}"""), now), I18n.t("provider.sakana.noQuota"));
    }

    [Fact] public void CommandCode()
    {
        const string active = """{"success":true,"data":{"status":"active","planId":"individual-pro-v1","currentPeriodEnd":"2027-02-01T00:00:00.000Z"}}""";
        ProviderSnapshot Read(string credits, string subscription = active) => KeyProviders.ReadCommandCode(J(credits), J(subscription), now);
        var s = Read("""
            {"credits":{"monthlyCredits":20,"monthlyCreditsGranted":80,"purchasedCredits":12.5,"freeCredits":3},
             "windowLimits":{"limited":true,"fiveHour":{"used":4,"cap":16,"resetAt":1800007200000},"weekly":{"used":40,"cap":40,"resetAt":"1800259200000"}}}
            """);
        Eq("窗口", (Kinds(s), string.Join("|", s.Windows.Select(w => w.UsedPercent))), ("5h|week|-", "25|100|75")); // monthlyCredits 是剩下的
        Eq("重置", s.Windows.Select(w => w.ResetsAt), new[] { now.AddHours(2), now.AddDays(3), Iso("2027-02-01T00:00:00Z")!.Value });
        Eq("余额", (Values(s), Amounts(s)), ("20 Credits|$12.50|$3.00", "USD:topped_up:12.5|USD:granted:3"));
        // 没给每月总量就不画每月的环；只按量付费的没有窗口。
        s = Read("""{"credits":{"monthlyCredits":20,"purchasedCredits":0},"windowLimits":{"limited":true,"fiveHour":{"used":0,"cap":16}}}""");
        Eq("没有总量", (string.Join("|", s.Windows.Select(w => w.Id)), Values(s)), ("5h", "20 Credits|$0.00"));
        s = Read("""{"credits":{"monthlyCredits":0,"purchasedCredits":9},"windowLimits":{"limited":false,"fiveHour":{"used":0,"cap":16}}}""", """{"success":true,"data":null}""");
        Eq("按量付费", (s.Windows.Count, Values(s)), (0, "$9.00"));
    }

    [Fact] public void OpenAICosts()
    {
        var first = KeyProviders.ReadOpenAICosts(J("""{"object":"page","data":[{"object":"bucket","results":[{"amount":{"value":12.5,"currency":"usd"}}]},{"object":"bucket","results":[]}],"has_more":true,"next_page":"page_2"}"""));
        var last = KeyProviders.ReadOpenAICosts(J("""{"object":"page","data":[{"object":"bucket","results":[{"amount":{"value":0.06,"currency":"usd"}},{"amount":{"value":1000,"currency":"usd"}}]}],"has_more":false,"next_page":null}"""));
        Eq("每页每天都加上", (first.Dollars, first.Next, Math.Round(last.Dollars, 2), last.Next), (12.5, "page_2", 1000.06, (string?)null));
        // 月份按 UTC 算，和本机时区无关。
        Eq("月初", new[] { "2026-12-31T20:00:00-08:00", "2027-01-01T07:59:00+08:00" }.Select(x => KeyProviders.MonthStart(Iso(x)!.Value).ToString("yyyy-MM-dd HH:mm zzz")), new[] { "2027-01-01 00:00 +00:00", "2026-12-01 00:00 +00:00" });
    }

    /// 花费不能当成余额：不进余额走势，也不算剩余；窗口为空也不能按余额类显示。
    [Fact] public void SpendingIsNotABalance()
    {
        QuotaEntry entry = new(new() { Id = "a", Provider = "openaiapi" }, new() { Snapshot = new(null, now) { Balances = [new(Msg.Of("provider.spending.month", ("year", 2026), ("month", 12)), "$12.34", null)] } });
        Eq("种类", (entry.IsBalance, entry.IsSpending, entry.State.Snapshot!.Tightest), (false, true, (QuotaWindow?)null));
        Eq("词条", entry.State.Snapshot.Balances[0].Label.Text, "2026 年 12 月已花");
    }

    [Fact] public void ClaudeCost()
    {
        var month = Iso("2027-01-01T07:58:00+08:00")!.Value; // UTC 还是 12 月
        var s = KeyProviders.ReadClaudeCost(J("""{"data":[{"cost":{"amount":"41280.000000","currency":"USD","list_amount":"45000.000000","requests":1520}}],"data_refreshed_at":"2026-12-26T08:02:11Z","has_more":false,"next_page":null}"""), month);
        Eq("单位是美分", $"{s.Balances[0].Label} {Values(s)} {s.Balances[0].Detail} {s.Amounts.Count} {s.Notes.Single().Key}", "2026 年 12 月已花 $412.80 按 UTC 月份，不含余额 0 provider.claudeapi.delay");
        // 官方还没更新到本月，不能写 $0；更新过了，就是真的没花。
        Throws("还没有数据", () => KeyProviders.ReadClaudeCost(J("""{"data":[],"data_refreshed_at":null}"""), month), I18n.t("provider.claudeapi.notReady"));
        // 泰国、沙特、伊朗的系统区域用别的历法，发给官方的日期必须还是公历。
        var culture = CultureInfo.CurrentCulture;
        try
        {
            Eq("起始日期", new[] { "th-TH", "ar-SA", "fa-IR" }.Select(name => { CultureInfo.CurrentCulture = new(name); return KeyProviders.ClaudeCostUrl(month).Split('=')[1]; }), Enumerable.Repeat("2026-12-01T00:00:00Z", 3));
        }
        finally { CultureInfo.CurrentCulture = culture; }
        Eq("真的没花", Values(KeyProviders.ReadClaudeCost(J("""{"data":[],"data_refreshed_at":"2026-12-26T08:02:11Z"}"""), month)), "$0.00");
    }
}
