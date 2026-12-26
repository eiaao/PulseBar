using System.Text.Json;
using System.Text.RegularExpressions;

namespace PulseBar;

/// 几家命令行来源共用的提示和错误。登录都由各自的 CLI 管，这里只读它输出的额度。
static class Cli
{
    public static ProviderException NotFound(string tool, string install, string login) => new(Msg.Of("provider.cli.notFound", ("tool", tool), ("install", install), ("login", login)));
    public static ProviderException SignedOut(string provider, string login) => new(Msg.Of("provider.cli.signedOut", ("provider", provider), ("command", login)));
    public static ProviderException NoQuota(string provider) => new(Msg.Of("provider.cli.noQuota", ("provider", provider)));
    public static Msg Reply(string provider, string reason) => Msg.Of("error.vendorReply", ("provider", provider), ("reason", reason));

    /// 出错的原因是 stderr 里的 JSON（bl、qwencloud）；不是 JSON 就用原话。
    public static string Reason(int code, string errors)
    {
        try { using var doc = JsonDocument.Parse(errors); if (doc.RootElement.Get("error")?.Str("message") is { } message) return message; }
        catch (JsonException) { }
        return CommandLine.Reason(code, errors);
    }
}

/// 阿里云百炼的 Coding Plan 和 Token Plan 个人版：只调用官方 CLI `bl`。
/// 输出格式见 https://github.com/modelstudioai/cli 的 packages/commands/src/commands/usage/coding-plan.ts 和 token-plan.ts
static partial class BailianProvider
{
    public static readonly string[] Tools = [@"%APPDATA%\npm\bl.cmd"];
    const string Login = "bl auth login --oauth";

    public static async Task<ProviderSnapshot> Fetch(ProviderContext c)
    {
        var tool = CommandLine.Find(c.Source, "bl.cmd", "bl.exe") ?? throw Cli.NotFound("bl", "npm install -g bailian-cli", Login);
        // 不设 NO_UPDATE_NOTIFIER 的话，bl 会顺便把自己升级。
        Task<(int, string, string)> Run(string plan) => CommandLine.Run(tool, "bl", c.ProbeDirectory, 30, [("DO_NOT_TRACK", "1"), ("NO_UPDATE_NOTIFIER", "1")], "usage", plan, "--output", "json");
        // 先后运行，免得两个 bl 同时续期登录。
        var coding = await Run("coding-plan");
        return Read(coding, await Run("token-plan"), DateTimeOffset.Now);
    }

    /// 比例是 0–1，时间是毫秒。两个套餐分别查，其中一个失败时另一个照常显示。
    public static ProviderSnapshot Read((int Code, string Output, string Errors) coding, (int Code, string Output, string Errors) token, DateTimeOffset now)
    {
        List<(string Plan, string Id, double Seconds, double Used, double? Reset)> items = [];
        List<Msg> notes = [];
        string? tier = null;
        // 没登录时直接报错，因为两个套餐共用一个登录；其他错误只影响这一个套餐。
        bool Succeeded((int Code, string Output, string Errors) result, string plan)
        {
            if (result.Code == 3) throw Cli.SignedOut("bl", Login);
            if (result.Code != 0) notes.Add(Cli.Reply(plan, Cli.Reason(result.Code, result.Errors)));
            return result.Code == 0;
        }
        if (Succeeded(coding, "Coding Plan"))
        {
            // 没有生效的套餐时是 `{}`；某个周期没有数据时，那一段里没有 `percentage`。
            using var doc = JsonDocument.Parse(coding.Output);
            tier = KeyProviders.PlanName(doc.RootElement.Str("instanceType"));
            foreach (var (id, field, seconds) in new[] { ("5h", "per5Hour", 5 * 3600.0), ("weekly", "perWeek", 7 * 86400), ("monthly", "perBillMonth", 30 * 86400) })
                if (doc.RootElement.Get(field) is { } window && window.Num("percentage") is { } used) items.Add(("Coding Plan", id, seconds, used, window.Num("resetTime")));
        }
        if (Succeeded(token, "Token Plan"))
        {
            // 字段名按周期拼出来，如 `per5HourPercentage`、`per1WeekResetTime`；没有数据时只有 `hasQuotaData: false`。
            using var doc = JsonDocument.Parse(token.Output);
            List<(string, string, double, double, double?)> found = [];
            foreach (var field in doc.RootElement.EnumerateObject())
                if (Period().Match(field.Name) is { Success: true } match && doc.RootElement.Num(field.Name) is { } used)
                    found.Add(("Token Plan", match.Groups[1].Value, int.Parse(match.Groups[2].Value) * 3600.0 * match.Groups[3].Value switch { "Hour" => 1, "Day" => 24, "Week" => 24 * 7, _ => 24 * 30 }, used, doc.RootElement.Num(match.Groups[1].Value + "ResetTime")));
            items.AddRange(found.OrderBy(f => f.Item3));
        }
        if (items.Count == 0) throw new ProviderException(notes.FirstOrDefault() ?? Msg.Of("provider.bailian.noPlan"));
        var plans = items.Select(i => i.Plan).Distinct().ToList();
        return new(plans is ["Coding Plan"] ? tier : null, now)
        {
            Notes = notes,
            // 月的长度不固定，不用来算是否超速。
            Windows = [.. items.Select(i => new QuotaWindow($"{i.Plan}-{i.Id}", QuotaWindow.LabelFor(i.Seconds, plans.Count > 1 ? Msg.Quoted(i.Plan) : null), i.Used * 100, Parse.Millis(i.Reset), i.Seconds < 27 * 86400 ? i.Seconds : null))],
        };
    }

    [GeneratedRegex("^(per([0-9]+)(Hour|Day|Week|Month))Percentage$")] private static partial Regex Period();
}
