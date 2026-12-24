using System.Net;
using System.Net.Sockets;

namespace PulseBar;

public enum SyncLinkState { Connecting, Online, Failed }
/// 和一台机器连得怎么样。`Problem` 是最近一次失败的原因。
public readonly record struct SyncLink(SyncLinkState State, Msg? Problem = null);

/// 去别的机器拉数据：每台一个循环，连上后每 30 秒拉一次它的变化。一次打开同步用一个，换码和退出时整个换掉。
/// `changed`：连接状态变了；`stored`：写完了一次拉取，设备列表要重读；`updated`：内容变了，或者刚连上。都在后台线程上触发。
sealed class SyncPuller(string me, SyncGroup group, string devicesPath, Func<SyncHello> hello, Action changed, Action stored, Action updated)
{
    static readonly TimeSpan interval = TimeSpan.FromSeconds(30), connecting = TimeSpan.FromSeconds(3), reply = TimeSpan.FromSeconds(60);
    /// 系统报的地址里可能有连不上的网卡，最多试这么多个。
    const int MaxFound = 6;

    /// 一台机器的循环；还不知道是哪台的手动地址，也用它一直试。
    sealed class Loop(CancellationToken all)
    {
        readonly SemaphoreSlim wake = new(0);
        public readonly CancellationTokenSource Stop = CancellationTokenSource.CreateLinkedTokenSource(all);
        /// 为空是离线：没有地址可试，或者只剩上次的地址又连不上。
        public SyncLink? Link = new(SyncLinkState.Connecting);
        public bool Online => Link?.State == SyncLinkState.Online;
        /// 刚发现的地址，新的在前。`Instance` 是广播里的名字，撤掉时用来对上。
        public List<IPEndPoint> Found = [];
        public string? Instance;
        /// 手动输入的，和上次连上的。
        public string? Manual, Last;

        public void Wake() { if (wake.CurrentCount == 0) wake.Release(); }
        /// 等下一轮，或者被提前叫醒。
        public Task Sleep() => wake.WaitAsync(interval, Stop.Token);
    }

    readonly Lock gate = new();
    readonly CancellationTokenSource stop = new();
    /// 键是设备 ID；`probes` 的键是手动输入的地址。
    readonly Dictionary<string, Loop> loops = [], probes = [];
    HashSet<string> removed = [];

    /// 每台的连接状态，键是设备 ID；离线的不在里面。
    public Dictionary<string, SyncLink> Links => Of(loops);
    /// 手动输入、还没连通过的地址。
    public Dictionary<string, SyncLink> Addresses => Of(probes);
    Dictionary<string, SyncLink> Of(Dictionary<string, Loop> all) { lock (gate) return all.Where(l => l.Value.Link is not null).ToDictionary(l => l.Key, l => l.Value.Link!.Value); }

    /// `last`：每台上次连上的地址。
    public void Start(IEnumerable<SyncDevice> devices, IEnumerable<string> removed, IReadOnlyDictionary<string, string> last)
    {
        lock (gate) this.removed = [.. removed];
        foreach (var d in devices) Follow(d.Id, d.Address, last.GetValueOrDefault(d.Id));
    }

    public void Stop() => stop.Cancel();

    /// 打开面板时：不等下一轮，马上拉。
    public void PullNow() { lock (gate) foreach (var loop in loops.Values.Concat(probes.Values)) loop.Wake(); }

    // MARK: 跟着哪些机器

    /// 系统又看到了这些。地址有新的就叫醒正在等着重试的循环。
    public void Discovered(List<ServiceBrowser.Found> found)
    {
        foreach (var f in found)
            lock (gate)
            {
                if (f.Gone)
                {
                    foreach (var gone in loops.Values.Where(l => l.Instance == f.Instance)) (gone.Instance, gone.Found) = (null, []);
                    continue;
                }
                if (f.Addresses.Count == 0 || f.Txt.GetValueOrDefault("v") != $"{SyncLimits.Version}" || f.Txt.GetValueOrDefault("g") != group.Tag
                    || f.Txt.GetValueOrDefault("id") is not { } id || id == me || removed.Contains(id)) continue;
                if (!loops.TryGetValue(id, out var loop)) loop = Begin(id, l => l.Found = f.Addresses);
                // 每张网卡各报一次，合起来；端口变了说明对方重新启动过，旧的都不能用了。
                var known = loop.Found.Where(a => a.Port == f.Addresses[0].Port).ToList();
                var fresh = f.Addresses.Except(known).ToList();
                (loop.Instance, loop.Found) = (f.Instance, [.. fresh.Concat(known).Take(MaxFound)]);
                if (fresh.Count > 0 && !loop.Online) loop.Wake();
            }
    }

    /// 跟着一台机器。已经在跟着时，新地址只是多一个可以试的，叫醒它马上试。
    public void Follow(string id, string? address, string? lastAddress = null)
    {
        lock (gate)
        {
            if (removed.Contains(id)) return;
            if (!loops.TryGetValue(id, out var loop)) { Begin(id, l => (l.Manual, l.Last) = (address, lastAddress)); return; }
            if (address is null) return;
            loop.Manual = address;
            if (!loop.Online) loop.Wake();
        }
    }

    Loop Begin(string id, Action<Loop> prepare)
    {
        var loop = loops[id] = new(stop.Token);
        prepare(loop);
        _ = Task.Run(() => Pull(id, loop));
        return loop;
    }

    /// 手动输入的“地址:端口”。格式不对返回 false。
    public bool Connect(string address)
    {
        if (Endpoint(address) is null) return false;
        lock (gate)
        {
            if (probes.ContainsKey(address)) return true;
            var loop = probes[address] = new(stop.Token);
            _ = Task.Run(() => Probe(address, loop));
        }
        changed();
        return true;
    }

    public void Forget(string address) { lock (gate) if (probes.Remove(address, out var loop)) loop.Stop.Cancel(); }

    /// 停止往来。之后再删数据：正在写的一次拉取先写完，还没写的看到已取消就不写了。
    public void Remove(string id)
    {
        lock (gate)
        {
            removed.Add(id);
            if (loops.Remove(id, out var loop)) loop.Stop.Cancel();
        }
    }

    public void Restore(string id, string? address, string? lastAddress)
    {
        lock (gate) removed.Remove(id);
        // 都没有时等系统再次发现它。
        if ((address ?? lastAddress) is not null) Follow(id, address, lastAddress);
    }

    internal static EndPoint? Endpoint(string address)
    {
        var colon = address.LastIndexOf(':');
        if (colon < 0 || !ushort.TryParse(address[(colon + 1)..], out var port) || port == 0) return null;
        var host = address[..colon].Trim('[', ']', ' ');
        return IPAddress.TryParse(host, out var ip) ? new IPEndPoint(ip, port) : Uri.CheckHostName(host) == UriHostNameType.Dns ? new DnsEndPoint(host, port) : null;
    }

    // MARK: 连接和拉取

    /// 一直试一个手动输入的地址，直到知道它是哪台机器，再交给那台机器的循环。
    async Task Probe(string address, Loop loop)
    {
        try
        {
            while (true)
            {
                try
                {
                    var peer = await Open(Endpoint(address)!, loop.Stop.Token);
                    peer.Connection.Dispose();
                    lock (gate)
                    {
                        if (peer.Hello.Id == me || removed.Contains(peer.Hello.Id)) throw SyncException.Removed;
                        if (!probes.Remove(address)) return;
                    }
                    Follow(peer.Hello.Id, address);
                    changed();
                    return;
                }
                catch (Exception e) when (Expected(e)) { Set(loop, new(SyncLinkState.Failed, Describe(e))); }
                await loop.Sleep();
            }
        }
        catch (OperationCanceledException) { }
    }

    /// 每轮依次试刚发现的、上次连上的、手动输入的地址，都不行就等下一轮；断开后也一直试，直到移除它或停止同步。
    /// 对方的广播可能收不到，系统再次查询的间隔会越来越长，不能只等它。
    async Task Pull(string id, Loop loop)
    {
        var retried = DateTimeOffset.MinValue;
        try
        {
            while (true)
            {
                var dropped = false;
                var addresses = Candidates(loop);
                if (addresses.Count == 0) Set(loop, null);
                foreach (var address in addresses)
                {
                    try { await Exchange(id, loop, address); }
                    catch (Exception e) when (Expected(e)) { dropped = Failed(loop, e); }
                    if (dropped) break;
                }
                // 断线后马上再试一次。刚这样试过就照常等，免得一连上就断的机器不停地重连。
                if (dropped && DateTimeOffset.UtcNow - retried > interval) { retried = DateTimeOffset.UtcNow; continue; }
                await loop.Sleep();
            }
        }
        catch (OperationCanceledException) { }
    }

    List<string> Candidates(Loop loop) { lock (gate) return [.. loop.Found.Select(a => a.ToString()).Append(loop.Last).Append(loop.Manual).OfType<string>().Distinct()]; }

    /// 返回失败前是不是连着的。只剩上次的地址可试时，对方多半是关着，算离线，不算出错。
    bool Failed(Loop loop, Exception e)
    {
        bool online, off;
        lock (gate) (online, off) = (loop.Online, loop.Found.Count == 0 && loop.Manual is null);
        Set(loop, off ? null : new(SyncLinkState.Failed, Describe(e)));
        return online;
    }

    void Set(Loop loop, SyncLink? link)
    {
        lock (gate)
        {
            if (loop.Link?.State == link?.State && loop.Link?.Problem?.Text == link?.Problem?.Text) return;
            loop.Link = link;
        }
        changed();
    }

    static bool Expected(Exception e) => e is MsgException or SocketException or IOException or UnauthorizedAccessException or Microsoft.Data.Sqlite.SqliteException;

    static Msg Describe(Exception e) => e switch
    {
        SocketException => Msg.Of("error.sync.network", ("reason", Msg.From(e))),
        IOException { InnerException: SocketException } or EndOfStreamException => SyncException.Closed.Msg,
        _ => Msg.From(e),
    };

    /// `ClockOffset` 是对方的时钟减本机的，单位是秒，收到 hello 时算一次。
    readonly record struct Peer(SyncConnection Connection, SyncHello Hello, double ClockOffset, string Address);

    /// 连上并互相确认身份。
    async Task<Peer> Open(EndPoint endpoint, CancellationToken token)
    {
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(token);
        var socket = new Socket(SocketType.Stream, ProtocolType.Tcp);
        var connection = default(SyncConnection);
        try
        {
            limit.CancelAfter(connecting);
            await socket.ConnectAsync(endpoint, limit.Token);
            connection = new(socket);
            limit.CancelAfter(SyncCenter.Handshake);
            await connection.Open(group, client: true, limit.Token);
            await connection.Send(SyncJson.Encode(new SyncMessage { Hello = hello() }), limit.Token);
            var answer = SyncJson.Read(await connection.Receive(limit.Token));
            if (answer.Error is { } reason) throw SyncJson.Refusal(reason, answer.V);
            if (answer.Hello is not { IsValid: true } theirs) throw SyncException.Invalid("hello");
            if (theirs.V != SyncLimits.Version) throw SyncJson.Refusal("version", theirs.V);
            var remote = (IPEndPoint)socket.RemoteEndPoint!;
            if (remote.Address.IsIPv4MappedToIPv6) remote = new(remote.Address.MapToIPv4(), remote.Port);
            return new(connection, theirs, (theirs.Now - DateTimeOffset.UtcNow.Ms()) / 1000.0, remote.ToString());
        }
        catch (Exception e)
        {
            if (connection is null) socket.Dispose(); else connection.Dispose();
            if (e is OperationCanceledException && !token.IsCancellationRequested) throw SyncException.Timeout;
            throw;
        }
    }

    /// 连上并一直拉，直到出错。
    async Task Exchange(string id, Loop loop, string address)
    {
        var token = loop.Stop.Token;
        var peer = await Open(Endpoint(address)!, token);
        using var connection = peer.Connection;
        if (peer.Hello.Id != id)
        {
            // 这个地址现在是另一台机器的。
            bool manual, last;
            lock (gate)
            {
                (manual, last) = (loop.Manual == address, loop.Last == address);
                if (manual) loop.Manual = null;
                if (last) loop.Last = null;
                loop.Found.RemoveAll(a => a.ToString() == address);
            }
            if (last) using (var devices = new DeviceStore(devicesPath)) devices.ForgetLastAddress(id);
            if (manual && peer.Hello.Id != me) Follow(peer.Hello.Id, address);
            throw SyncException.Closed;
        }
        while (true)
        {
            SyncBatch batch;
            using (var devices = new DeviceStore(devicesPath)) batch = new(devices.IsRemoved(id) ? throw SyncException.Removed : devices.NextPull(id));
            for (var more = true; more;)
            {
                var page = await Ask(connection, batch.Pull, token);
                batch.Add(page);
                more = page.Usage.More || page.History.More;
            }
            string? manual;
            lock (gate) manual = loop.Manual;
            using (var devices = new DeviceStore(devicesPath)) devices.Apply(batch, peer.Hello, peer.ClockOffset, manual, peer.Address, DateTimeOffset.UtcNow, token);
            stored(); // 先重读列表再标成在线，否则会有一瞬间在线却不在列表里
            bool first;
            lock (gate) (first, loop.Last, loop.Link) = (!loop.Online, peer.Address, new(SyncLinkState.Online));
            if (first || batch.HasNews) updated();
            await loop.Sleep();
        }
    }

    static async Task<SyncReply> Ask(SyncConnection connection, SyncPull pull, CancellationToken token)
    {
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(token);
        limit.CancelAfter(reply);
        try
        {
            await connection.Send(SyncJson.Encode(new SyncMessage { Pull = pull }), limit.Token);
            return SyncJson.ReadReply(await connection.Receive(limit.Token));
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested) { throw SyncException.Timeout; }
    }
}
