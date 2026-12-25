using System.Collections;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace PulseBar;

/// Windows 防火墙放不放别的电脑连进来。
public enum FirewallState
{
    /// 防火墙关着，或者已经放行。
    Open,
    /// 没放行，这个程序也还没有任何入站规则。这时开始监听，系统就会弹窗。
    NoRule,
    /// 有规则，但局域网用到的网络里至少有一种没放行：在系统弹窗里没点允许，或者只允许了专用网络。系统不会再弹窗，照常监听，别的网络还能用。
    Blocked,
    /// 由管理策略控制，或设成了拒绝所有传入连接，加规则也没用。
    Managed,
}

/// 一条规则里判断要用到的部分。
public readonly record struct FirewallRule(string? Program, bool Allow, int Profiles, int Protocol = FirewallRule.Tcp, bool Enabled = true, bool Inbound = true)
{
    public const int Tcp = 6, AnyProtocol = 256;
}

/// 查防火墙不需要管理员权限；放行需要，由提权启动的另一个本程序做。
public static class Firewall
{
    public const string AllowArgument = "--allow-firewall";
    const int Domain = 1, Private = 2, Public = 4, AllProfiles = int.MaxValue;
    const int Inbound = 1, Allowed = 1;

    /// `profiles`：局域网用到的配置里，防火墙开着的那几种。阻止规则优先于放行规则。规则里另外限定的端口和对方地址不看。
    public static FirewallState Judge(string program, int profiles, bool rulesWork, IEnumerable<FirewallRule> rules)
    {
        if (profiles == 0) return FirewallState.Open;
        if (!rulesWork) return FirewallState.Managed;
        var (allowed, any) = (0, false);
        foreach (var r in rules)
        {
            if (!r.Enabled || !r.Inbound || !IsFor(program, r.Program)) continue;
            any = true;
            if (r.Protocol is not (FirewallRule.Tcp or FirewallRule.AnyProtocol)) continue;
            if (r.Allow) allowed |= r.Profiles; else if ((r.Profiles & profiles) != 0) return FirewallState.Blocked;
        }
        return (profiles & ~allowed) == 0 ? FirewallState.Open : any ? FirewallState.Blocked : FirewallState.NoRule;
    }

    static bool IsFor(string program, string? rule) => rule is not null && program.Equals(Environment.ExpandEnvironmentVariables(rule), StringComparison.OrdinalIgnoreCase);

    /// 读不到时当作没挡：不能凭猜测说用户的防火墙有问题，也不能因此不监听。
    public static FirewallState Read(string program)
    {
        try
        {
            var policy = (INetFwPolicy2)new NetFwPolicy2();
            var used = LanProfiles() is > 0 and var lan ? lan : policy.CurrentProfileTypes;
            var profiles = new[] { Domain, Private, Public }.Where(p => (used & p) != 0 && policy[p]).Sum();
            return Judge(program, profiles, policy.LocalPolicyModifyState == 0, ((IEnumerable)policy.Rules).Cast<INetFwRule>().Select(r => new FirewallRule(r.ApplicationName, r.Action == Allowed, r.Profiles, r.Protocol, r.Enabled, r.Direction == Inbound)));
        }
        catch (Exception e) when (e is COMException or UnauthorizedAccessException or InvalidCastException) { return FirewallState.Open; }
    }

    /// 删掉针对这个程序的阻止规则，加一条只限 TCP 和本地子网的放行规则。要管理员权限。返回 0 或错误码。
    public static int Allow(string program)
    {
        try
        {
            var rules = ((INetFwPolicy2)new NetFwPolicy2()).Rules;
            foreach (var r in ((IEnumerable)rules).Cast<INetFwRule>().Where(r => r.Direction == Inbound && r.Action != Allowed && IsFor(program, r.ApplicationName)).ToList())
            {
                // 只能按名字删，而系统建的规则常常重名，别处的 PulseBar 也可能叫这个名字，所以先改成独一无二的。
                r.Name = $"{App.Name}-{Guid.NewGuid()}";
                rules.Remove(r.Name);
            }
            var rule = (INetFwRule)new NetFwRule();
            (rule.Name, rule.ApplicationName, rule.Protocol, rule.RemoteAddresses) = (App.Name, program, FirewallRule.Tcp, "LocalSubnet");
            (rule.Direction, rule.Action, rule.Profiles, rule.Enabled) = (Inbound, Allowed, AllProfiles, true);
            rules.Add(rule);
            return 0;
        }
        catch (Exception e) when (e is COMException or UnauthorizedAccessException) { return e.HResult; }
    }

    /// 局域网网卡：连着的有线和无线网卡，有网关。VPN、虚拟机的网卡别的机器连不上。
    public static IEnumerable<NetworkInterface> LanAdapters() => NetworkInterface.GetAllNetworkInterfaces()
        .Where(n => n.OperationalStatus == OperationalStatus.Up && n.NetworkInterfaceType is NetworkInterfaceType.Ethernet or NetworkInterfaceType.GigabitEthernet or NetworkInterfaceType.Wireless80211)
        .Where(n => n.GetIPProperties().GatewayAddresses.Any(g => g.Address.AddressFamily == AddressFamily.InterNetwork));

    /// 防火墙按网卡所在的网络用不同的配置。代理软件的虚拟网卡往往算公用网络，不能算进来。还没连上网时为 0。
    static int LanProfiles()
    {
        var adapters = LanAdapters().Select(n => Guid.Parse(n.Id)).ToHashSet();
        return ((INetworkListManager)new NetworkListManager()).GetNetworkConnections().Cast<INetworkConnection>().Where(c => adapters.Contains(c.GetAdapterId()))
            .Aggregate(0, (all, c) => all | c.GetNetwork().GetCategory() switch { 0 => Public, 1 => Private, _ => Domain });
    }

    // MARK: 系统接口，编号见 Windows SDK 的 netfw.idl 和 netlistmgr.idl

    [ComImport, Guid("E2B3C97F-6AE1-41AC-817A-F6F92166D7DD")] class NetFwPolicy2;
    [ComImport, Guid("2C5BC43E-3369-4C33-AB0C-BE9469677AF4")] class NetFwRule;
    [ComImport, Guid("DCB00C01-570F-4A9B-8D69-199FDBA5723B")] class NetworkListManager;

    [ComImport, Guid("98325047-C671-4174-8D81-DEFCD3F03186"), InterfaceType(ComInterfaceType.InterfaceIsIDispatch)]
    interface INetFwPolicy2
    {
        [DispId(1)] int CurrentProfileTypes { get; }
        /// 带参数的属性要写成索引器，写成方法会报找不到成员。
        [IndexerName("FirewallEnabled")] bool this[int profile] { [DispId(2)] get; }
        [DispId(7)] INetFwRules Rules { get; }
        [DispId(15)] int LocalPolicyModifyState { get; }
    }

    [ComImport, Guid("9C4C6277-5027-441E-AFAE-CA1F542DA009"), InterfaceType(ComInterfaceType.InterfaceIsIDispatch)]
    interface INetFwRules
    {
        [DispId(2)] void Add(INetFwRule rule);
        [DispId(3)] void Remove(string name);
    }

    [ComImport, Guid("AF230D27-BABA-4E42-ACED-F524F22CFCE2"), InterfaceType(ComInterfaceType.InterfaceIsIDispatch)]
    interface INetFwRule
    {
        [DispId(1)] string Name { get; set; }
        [DispId(3)] string? ApplicationName { get; set; }
        [DispId(5)] int Protocol { get; set; }
        [DispId(9)] string RemoteAddresses { get; set; }
        [DispId(11)] int Direction { get; set; }
        [DispId(14)] bool Enabled { get; set; }
        [DispId(16)] int Profiles { get; set; }
        [DispId(18)] int Action { get; set; }
    }

    [ComImport, Guid("DCB00000-570F-4A9B-8D69-199FDBA5723B"), InterfaceType(ComInterfaceType.InterfaceIsIDispatch)]
    interface INetworkListManager { [DispId(3)] IEnumerable GetNetworkConnections(); }

    [ComImport, Guid("DCB00002-570F-4A9B-8D69-199FDBA5723B"), InterfaceType(ComInterfaceType.InterfaceIsIDispatch)]
    interface INetwork { [DispId(12)] int GetCategory(); }

    /// GUID 不能经 IDispatch 返回，所以这个按虚表调，前面几个只为占位。
    [ComImport, Guid("DCB00005-570F-4A9B-8D69-199FDBA5723B"), InterfaceType(ComInterfaceType.InterfaceIsDual)]
    interface INetworkConnection
    {
        INetwork GetNetwork();
        bool IsConnectedToInternet { get; }
        bool IsConnected { get; }
        int GetConnectivity();
        Guid GetConnectionId();
        Guid GetAdapterId();
    }
}
