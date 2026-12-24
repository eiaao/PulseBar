using System.Runtime.InteropServices;

namespace PulseBar;

/// 统计和界面用的时区：设置里指定的，没指定就跟随系统。界面上的日期和钟点都从 `Wall` 取，不要用 `LocalDateTime`。
public static class Clock
{
    public static TimeZoneInfo Zone { get; private set; } = TimeZoneInfo.Local;

    /// `id` 是 IANA 名称，为空表示跟随系统；这台系统不认识的也按跟随系统处理。系统可能刚换过时区，每次都重新读。
    public static void Use(string? id)
    {
        TimeZoneInfo.ClearCachedData();
        Zone = id is not null && TimeZoneInfo.TryFindSystemTimeZoneById(id, out var zone) ? zone : TimeZoneInfo.Local;
    }

    public static DateTime Wall(this DateTimeOffset at) => TimeZoneInfo.ConvertTime(at, Zone).DateTime;
    public static DateTime Today => DateTimeOffset.Now.Wall().Date;
}

/// 设置里可以选的时区。名称是 IANA 的，不翻译，和 macOS 版一致。
public static class TimeZones
{
    static readonly string[] regions = ["Africa", "America", "Antarctica", "Arctic", "Asia", "Atlantic", "Australia", "Europe", "Indian", "Pacific"];
    /// ICU 的正式名称有几个还是旧拼写。
    static readonly Dictionary<string, string> renamed = new()
    {
        ["Asia/Calcutta"] = "Asia/Kolkata", ["Asia/Katmandu"] = "Asia/Kathmandu", ["Asia/Rangoon"] = "Asia/Yangon", ["Asia/Saigon"] = "Asia/Ho_Chi_Minh",
        ["America/Buenos_Aires"] = "America/Argentina/Buenos_Aires", ["America/Godthab"] = "America/Nuuk", ["Atlantic/Faeroe"] = "Atlantic/Faroe", ["Europe/Kiev"] = "Europe/Kyiv",
    };

    /// 四百多个，按名称排；只列这台系统算得出偏移的。
    public static IReadOnlyList<string> All { get; } = [.. Names().Select(id => renamed.GetValueOrDefault(id, id))
        .Where(id => regions.Contains(id.Split('/')[0]) && id.Contains('/') && TimeZoneInfo.TryFindSystemTimeZoneById(id, out _)).Distinct().Order(StringComparer.Ordinal)];

    /// 系统的时区，写成 IANA 名称；换算不了的用系统的写法。
    public static string System => TimeZoneInfo.TryConvertWindowsIdToIanaId(TimeZoneInfo.Local.Id, out var id) ? renamed.GetValueOrDefault(id, id) : TimeZoneInfo.Local.Id;

    /// 现在和 UTC 差多少，例如 `UTC+5:45`。
    public static string Offset(string id, DateTimeOffset now)
    {
        var minutes = TimeZoneInfo.TryFindSystemTimeZoneById(id, out var zone) ? (int)zone.GetUtcOffset(now).TotalMinutes : 0;
        return $"UTC{(minutes < 0 ? '−' : '+')}{Math.Abs(minutes) / 60}{(minutes % 60 == 0 ? "" : $":{Math.Abs(minutes) % 60:00}")}";
    }

    /// .NET 在 Windows 上只列得出一百多个系统时区，各地的名称问系统自带的 ICU 要。没有 ICU 的旧系统退回系统时区。
    static List<string> Names()
    {
        List<string> names = [];
        try
        {
            var list = ucal_openTimeZoneIDEnumeration(2, null, IntPtr.Zero, out var status); // 2：每个地点一个正式名称
            if (status > 0) throw new EntryPointNotFoundException();
            while (uenum_next(list, out _, out status) is var name && name != IntPtr.Zero) names.Add(Marshal.PtrToStringUTF8(name)!);
            uenum_close(list);
        }
        catch (Exception e) when (e is DllNotFoundException or EntryPointNotFoundException)
        {
            foreach (var zone in TimeZoneInfo.GetSystemTimeZones()) if (TimeZoneInfo.TryConvertWindowsIdToIanaId(zone.Id, out var id)) names.Add(id);
        }
        return names;
    }

    [DllImport("icu")] static extern IntPtr ucal_openTimeZoneIDEnumeration(int type, [MarshalAs(UnmanagedType.LPUTF8Str)] string? region, IntPtr offset, out int status);
    [DllImport("icu")] static extern IntPtr uenum_next(IntPtr list, out int length, out int status);
    [DllImport("icu")] static extern void uenum_close(IntPtr list);
}
