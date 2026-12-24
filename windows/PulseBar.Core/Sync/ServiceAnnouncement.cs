using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;

namespace PulseBar;

/// 用系统自带的 DNS-SD（dnsapi.dll）在局域网上广播一个服务，Mac 上的 Bonjour 能直接发现。
/// 系统在每张网卡上各报各的地址，换名字要撤掉重来。
public sealed class ServiceAnnouncement
{
    [StructLayout(LayoutKind.Sequential)] struct Request { public uint Version, Interface; public nint Instance, Callback, Context, Credentials; public int Unicast; }
    [DllImport("dnsapi", CharSet = CharSet.Unicode, SetLastError = true)] static extern nint DnsServiceConstructInstance(string name, string host, nint ip4, nint ip6, ushort port, ushort priority, ushort weight, uint count, string[] keys, string[] values);
    [DllImport("dnsapi")] static extern void DnsServiceFreeInstance(nint instance);
    [DllImport("dnsapi")] static extern unsafe uint DnsServiceRegister(Request* request, nint cancel);
    [DllImport("dnsapi")] static extern unsafe uint DnsServiceDeRegister(Request* request, nint cancel);

    const uint Pending = 9506; // DNS_REQUEST_PENDING
    unsafe Request* request;
    TaskCompletionSource<uint> done = new(TaskCreationOptions.RunContinuationsAsynchronously);

    /// `name` 是显示给人看的名字，`type` 形如 `_pulsebar._tcp`。
    public unsafe ServiceAnnouncement(string name, string type, ushort port, params (string Key, string Value)[] txt)
    {
        var instance = DnsServiceConstructInstance($"{Label(name)}.{type}.local", Environment.MachineName + ".local", 0, 0, port, 0, 0, (uint)txt.Length, [.. txt.Select(t => t.Key)], [.. txt.Select(t => t.Value)]);
        if (instance == 0) throw new Win32Exception();
        request = (Request*)NativeMemory.AllocZeroed((nuint)sizeof(Request));
        *request = new() { Version = 1, Instance = instance, Callback = (nint)(delegate* unmanaged<uint, nint, nint, void>)&Completed, Context = GCHandle.ToIntPtr(GCHandle.Alloc(this)) };
        var status = DnsServiceRegister(request, 0);
        if (status == Pending) return;
        Free();
        throw new Win32Exception((int)status);
    }

    /// 登记完成；不成功时抛出系统给的原因。
    public async Task Registered() { if (await done.Task is not 0 and var status) throw new Win32Exception((int)status); }

    /// 撤掉广播，别的机器会马上看到它离开。最多等 2 秒。
    public async Task Stop()
    {
        if (await done.Task != 0) { Free(); return; }
        done = new(TaskCreationOptions.RunContinuationsAsynchronously);
        if (Remove() != Pending) { Free(); return; }
        // 系统还没回话时不能释放它在用的内存，宁可留着。
        if (await Task.WhenAny(done.Task, Task.Delay(2000)) == done.Task) Free();
    }

    unsafe uint Remove() => DnsServiceDeRegister(request, 0);

    unsafe void Free()
    {
        DnsServiceFreeInstance(request->Instance);
        GCHandle.FromIntPtr(request->Context).Free();
        NativeMemory.Free(request);
        request = null;
    }

    [UnmanagedCallersOnly] static void Completed(uint status, nint context, nint instance)
    {
        if (instance != 0) DnsServiceFreeInstance(instance);
        ((ServiceAnnouncement)GCHandle.FromIntPtr(context).Target!).done.TrySetResult(status);
    }

    /// 名字里的点和反斜杠要转义；一段最多 63 个字节。
    internal static string Label(string name)
    {
        var text = new StringBuilder();
        var bytes = 0;
        foreach (var rune in name.EnumerateRunes())
        {
            if ((bytes += rune.Utf8SequenceLength) > 63) break;
            if (rune.Value is '.' or '\\') text.Append('\\');
            text.Append(rune.ToString());
        }
        return text.ToString();
    }
}
