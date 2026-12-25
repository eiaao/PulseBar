namespace PulseBar;

public sealed class FirewallTests
{
    const string exe = @"C:\Users\a\AppData\Local\top.pulsebar.app\current\PulseBar.exe";
    const int domain = 1, home = 2, cafe = 4, all = int.MaxValue;

    static FirewallRule Allow(int profiles, string program = exe) => new(program, true, profiles);
    static FirewallRule Block(int profiles, string program = exe) => new(program, false, profiles);
    static void Is(FirewallState want, int profiles, params FirewallRule[] rules) => Assert.Equal(want, Firewall.Judge(exe, profiles, true, rules));

    [Fact] public void OffShowsNothing() => Is(FirewallState.Open, 0, Block(all));

    [Fact] public void NeedsAnAllowRule()
    {
        Is(FirewallState.NoRule, cafe);
        Is(FirewallState.Open, cafe, Allow(all));
        Is(FirewallState.NoRule, cafe, Allow(all, @"D:\别处\PulseBar.exe"));
        Is(FirewallState.NoRule, cafe, Allow(all) with { Enabled = false }, Allow(all) with { Inbound = false });
        Is(FirewallState.Open, cafe, Allow(all, exe.ToLowerInvariant()) with { Protocol = FirewallRule.AnyProtocol });
    }

    /// 系统弹窗没点允许时建的是 TCP、UDP 各一条。
    [Fact] public void BlockWins()
    {
        Is(FirewallState.Blocked, cafe, Block(cafe), Block(cafe) with { Protocol = 17 });
        Is(FirewallState.Blocked, cafe, Allow(all), Block(cafe));
        Is(FirewallState.Open, cafe, Allow(all), Block(cafe) with { Enabled = false }, Block(all, @"D:\别处\PulseBar.exe"));
    }

    /// 已经有规则时系统不会再弹窗，要照常监听：例如弹窗里只勾了专用网络，又同时连着公用 Wi-Fi。停用的规则等于没有。
    [Fact] public void OnlyWithoutAnyRuleIsListeningHeld()
    {
        Is(FirewallState.Blocked, home | cafe, Allow(home));
        Is(FirewallState.Blocked, cafe, Allow(home));
        Is(FirewallState.Blocked, cafe, Block(home));
        Is(FirewallState.Blocked, cafe, Block(all) with { Protocol = 17 });
        Is(FirewallState.NoRule, home | cafe, Allow(all) with { Enabled = false }, Allow(all) with { Inbound = false }, Allow(all, @"D:\别处\PulseBar.exe"));
    }

    [Fact] public void OnlyProfilesInUseCount()
    {
        Is(FirewallState.Open, home, Allow(home), Block(cafe));
        // 有线和无线分别在两种网络里：两种都要放行。
        Is(FirewallState.Blocked, home | cafe, Allow(home));
        Is(FirewallState.Open, home | cafe, Allow(home), Allow(cafe));
        Is(FirewallState.Blocked, domain | home, Allow(all), Block(domain));
    }

    [Fact] public void PolicyOverridesRules()
    {
        Assert.Equal(FirewallState.Managed, Firewall.Judge(exe, domain, false, [Allow(all)]));
        Assert.Equal(FirewallState.Open, Firewall.Judge(exe, 0, false, []));
    }
}
