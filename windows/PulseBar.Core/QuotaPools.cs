namespace PulseBar;

// 写快照和独立 CLI 共用这份固定标识。自定义池名只用来判断是否同池。
internal static class QuotaPools
{
    public static string? Antigravity(string id) => id switch
    {
        "gemini-5h" or "gemini-weekly" => "Gemini",
        "3p-5h" or "3p-weekly" => "Claude pool",
        "gemini-argon-wtu-weekly" => "Argon",
        _ => null,
    };

    public static string? MiniMax(string id)
    {
        int end = id.LastIndexOf('-');
        if (end < 1 || id[end..] is not ("-5h" or "-weekly")) return null;
        var pool = id[..end];
        return pool == "模型" || string.IsNullOrWhiteSpace(pool) ? null : pool;
    }

    public static string? Model(string pool) => pool switch
    {
        "MiniMax-M2.5" => "M2.5",
        "MiniMax-M3" => "M3",
        "MiniMax-M4" => "M4",
        "general" => "General",
        _ => null,
    };
}
