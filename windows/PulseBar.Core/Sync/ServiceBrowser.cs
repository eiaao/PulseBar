using System.ComponentModel;
using System.Net;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace PulseBar;

/// 用系统自带的 DNS-SD（dnsapi.dll）找局域网上的服务。系统会反复回调，每张网卡各报各的地址，
/// 所以每次只是“又看到了这些”，由使用的一方合起来。
public sealed class ServiceBrowser
{
    /// `Gone`：对方撤掉了广播。
    public sealed record Found(string Instance, Dictionary<string, string> Txt, List<IPEndPoint> Addresses, bool Gone);

    [StructLayout(LayoutKind.Sequential)] struct Request { public uint Version, Interface; public nint Name, Callback, Context; }
    [StructLayout(LayoutKind.Sequential)] struct Record { public nint Next, Name; public ushort Type, Length; public uint Flags, Ttl, Reserved; public byte Data; }
    [DllImport("dnsapi")] static extern unsafe uint DnsServiceBrowse(Request* request, nint* cancel);
    [DllImport("dnsapi")] static extern unsafe uint DnsServiceBrowseCancel(nint* cancel);
    [DllImport("dnsapi")] static extern void DnsFree(nint data, int type);

    const uint Pending = 9506; // DNS_REQUEST_PENDING
    const int RecordList = 1, A = 1, Ptr = 12, Txt = 16, Aaaa = 28, Srv = 33;
    readonly Action<List<Found>> seen;
    unsafe nint* cancel;
    volatile bool stopped;

    /// `type` 形如 `_pulsebar._tcp`。`seen` 在系统的线程上调用。
    public unsafe ServiceBrowser(string type, Action<List<Found>> seen)
    {
        this.seen = seen;
        var name = Marshal.StringToHGlobalUni(type + ".local");
        cancel = (nint*)NativeMemory.AllocZeroed((nuint)sizeof(nint));
        var request = new Request { Version = 1, Name = name, Callback = (nint)(delegate* unmanaged<uint, nint, nint, void>)&Browsed, Context = GCHandle.ToIntPtr(GCHandle.Alloc(this)) };
        var status = DnsServiceBrowse(&request, cancel);
        if (status != Pending) throw new Win32Exception((int)status);
    }

    /// 取消以后系统可能还会回调一次，所以回调要用的那一点内存留着不放。
    public unsafe void Stop()
    {
        if (stopped) return;
        stopped = true;
        DnsServiceBrowseCancel(cancel);
    }

    [UnmanagedCallersOnly] static void Browsed(uint status, nint context, nint records)
    {
        var browser = (ServiceBrowser)GCHandle.FromIntPtr(context).Target!;
        try { if (status == 0 && !browser.stopped) browser.seen(Read(records)); }
        finally { if (records != 0) DnsFree(records, RecordList); }
    }

    static unsafe List<Found> Read(nint first)
    {
        Dictionary<string, bool> gone = [];
        Dictionary<string, (string Host, int Port)> services = [];
        Dictionary<string, Dictionary<string, string>> texts = [];
        List<(string Host, IPAddress Address)> hosts = [];
        static string Text(nint p) => Marshal.PtrToStringUni(p) ?? "";
        for (var r = (Record*)first; r != null; r = (Record*)r->Next)
        {
            var name = Text(r->Name);
            var data = &r->Data;
            switch (r->Type)
            {
                case Ptr: gone[Text(*(nint*)data)] = r->Ttl == 0; break;
                case Srv: services[name] = (Text(*(nint*)data), *(ushort*)(data + 12)); break;
                case Txt:
                    var pairs = texts[name] = [];
                    for (var i = 0; i < *(uint*)data; i++) if (Text(((nint*)(data + 8))[i]).Split('=', 2) is [var key, var value]) pairs[key] = value;
                    break;
                case A: hosts.Add((name, new(new ReadOnlySpan<byte>(data, 4)))); break;
                case Aaaa: hosts.Add((name, new(new ReadOnlySpan<byte>(data, 16)))); break;
            }
        }
        // 链路本地的 IPv6 地址要知道是哪张网卡才能用，这里没有，跳过；IPv4 排在前面。
        return [.. gone.Select(g => new Found(g.Key, texts.GetValueOrDefault(g.Key) ?? [], services.TryGetValue(g.Key, out var s)
            ? [.. hosts.Where(h => h.Host.Equals(s.Host, StringComparison.OrdinalIgnoreCase) && !h.Address.IsIPv6LinkLocal).OrderBy(h => h.Address.AddressFamily).Select(h => new IPEndPoint(h.Address, s.Port)).Distinct()] : [], g.Value))];
    }
}
