using System.Net;
using System.Net.Sockets;

namespace PulseBar;

/// 同步的设置，存在 settings.json 里；同步码在凭据管理器里。
public sealed class SyncSettings
{
    public bool On { get; set; }
    /// 正在退出：没清理完就关了应用的话，下次启动接着清，不再联网。
    public bool Leaving { get; set; }
    /// 显示在其他电脑上的名字；为空用计算机名。
    public string? Name { get; set; }
    /// 上次用的端口。别的机器可能手动输入过它，尽量不变。
    public int Port { get; set; }
}

/// 同步要用到的本机数据，由应用提供。
public interface ISyncHost
{
    /// 本机要发出去的状态。
    Task<SyncState> State();
    /// 历史库同一时间只有一处在用，要排队。
    Task<T> History<T>(Func<QuotaHistory, T> body);
    void SaveSettings();
}

public interface ISyncCodeStorage { string? Read(); void Save(string code); void Delete(); }

/// 存在凭据管理器里，和用户填的 API key 用同一套读写。
public sealed class CredentialSyncCode(string id) : ISyncCodeStorage
{
    public string? Read() => SecretStore.Read(id);
    public void Save(string code) => SecretStore.Save(id, code);
    public void Delete() => SecretStore.DeleteOrThrow(id);
}

/// 一条加密连接，见协议第三节。
sealed class SyncConnection : IDisposable
{
    readonly NetworkStream stream;
    SyncCipher? cipher;

    public SyncConnection(Socket socket)
    {
        // 对方合上盖子时不会断开连接，靠它发现。
        socket.NoDelay = true;
        socket.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, true);
        socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveTime, 30);
        socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveInterval, 10);
        socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveRetryCount, 3);
        stream = new(socket, ownsSocket: true);
    }

    public void Dispose() { stream.Dispose(); cipher?.Dispose(); }

    /// 连上以后完成握手。
    public async Task Open(SyncGroup group, bool client, CancellationToken stop)
    {
        byte[] mine = SyncCipher.Greeting(), theirs = new byte[SyncCipher.GreetingLength];
        if (client) await stream.WriteAsync(mine, stop);
        await stream.ReadExactlyAsync(theirs, stop);
        cipher = new(group, mine, theirs, client);
        if (!client) await stream.WriteAsync(mine, stop);
    }

    public async Task Send(byte[] plain, CancellationToken stop) => await stream.WriteAsync(cipher!.Seal(plain), stop);

    public async Task<byte[]> Receive(CancellationToken stop)
    {
        var head = new byte[4];
        await stream.ReadExactlyAsync(head, stop);
        var frame = new byte[4 + SyncCipher.BodyLength(head)];
        head.CopyTo(frame, 0);
        await stream.ReadExactlyAsync(frame.AsMemory(4), stop);
        return cipher!.Open(frame);
    }
}

/// 局域网同步的总开关：监听、广播、回复别的机器的拉取；去别的机器拉数据由 `SyncPuller` 做。除了连接，都在调用方的线程上（应用里是界面线程）。
public sealed class SyncCenter(string me, SyncSettings settings, ISyncCodeStorage secrets, string usagePath, string devicesPath, ISyncHost host, string app, bool discovers = true)
{
    public const string Service = "_pulsebar._tcp";
    internal static readonly TimeSpan Handshake = TimeSpan.FromSeconds(10);
    /// 同时最多有几条还没验证通过的连接。
    const int MaxUnverified = 8;

    /// 一次启动到停下之间的东西；换码和退出时整个换掉。
    sealed class Session(SyncGroup group)
    {
        public readonly SyncGroup Group = group;
        public readonly CancellationTokenSource Stop = new();
        public readonly Dictionary<SyncConnection, SyncHello?> Served = [];
        public Socket? Listener;
        public ServiceAnnouncement? Announcement;
        public SyncPuller? Puller;
        public ServiceBrowser? Browser;
    }

    Session? session;

    public string Me => me;
    public bool IsOn => settings.On;
    public SyncCode? Code { get; private set; }
    /// 已从本机同步库加载过设备列表。启动失败未加载完成时为 false。
    public bool HasLoadedDevices { get; private set; }
    /// 监听、广播或本机的库出了问题。
    public Msg? Problem { get; private set; }
    /// 正在监听的端口，手动输入地址时要告诉另一台。
    public int? Port { get; private set; }
    /// 防火墙开着、又还没有这个程序的规则时先不监听，免得系统弹出那个容易点错的窗口。本来别的机器也连不进来；去它们那里拉数据照常。
    public bool HoldsPort { get; private set; }
    /// 同步过的机器，按设备 ID 排；和已移除的机器，设备 ID 到名字。
    public List<SyncDevice> Devices { get; private set; } = [];
    public Dictionary<string, string> Removed { get; private set; } = [];
    /// 去每台机器拉数据的连接，键是设备 ID；离线的不在里面。
    public Dictionary<string, SyncLink> Links => session?.Puller?.Links ?? [];
    /// 手动输入、还没连通过的地址。
    public Dictionary<string, SyncLink> Addresses => session?.Puller?.Addresses ?? [];
    /// 别的机器的数据或设备列表每变一次就加一；只是又同步了一次、内容没变时不加，不用重新合计用量。
    public int Revision => revision;
    int revision;
    /// 可能在任何线程上触发。
    public event Action? Changed;
    /// 仅本机名称变更（不触发设备列表增删与手动归卡清理）。
    public event Action? DeviceNameChanged;
    void Updated() { Interlocked.Increment(ref revision); Changed?.Invoke(); }

    public string DeviceName => settings.Name ?? Environment.MachineName;
    /// 同步广播和握手用的非空名称；单机清空名称只影响 status.json，不向对端发空名。
    string SyncDeviceName => string.IsNullOrWhiteSpace(DeviceName) ? Environment.MachineName : DeviceName.Trim();
    /// 现在连着本机的机器。
    public List<SyncHello> Connected { get { if (session is not { } s) return []; lock (s.Served) return [.. s.Served.Values.OfType<SyncHello>().DistinctBy(h => h.Id).OrderBy(h => h.Id)]; } }

    // MARK: 打开、换码、退出

    /// 启动时：上次开着就接着同步。
    public async Task Resume()
    {
        if (!IsOn) return;
        try
        {
            if (settings.Leaving) { await Leave(); return; }
            await Run(SyncCode.Parse(secrets.Read() ?? "") ?? throw SyncException.Invalid("code"));
        }
        catch (Exception e) when (Expected(e)) { Problem = Msg.From(e); }
        Updated();
    }

    /// 打开同步，或者换一个码。换码时先断开所有连接，已经收到的数据保留。
    public async Task Join(SyncCode code)
    {
        await Stop();
        secrets.Save(code.Text);
        if (string.IsNullOrWhiteSpace(DeviceName)) settings.Name = Environment.MachineName;
        (settings.On, settings.Leaving) = (true, false);
        host.SaveSettings();
        await Run(code);
        Updated();
    }

    /// 数据清干净了才算退出；中途失败时仍是打开的，可以再退一次。
    public async Task Leave()
    {
        await Stop();
        settings.Leaving = true;
        host.SaveSettings();
        secrets.Delete();
        await Task.Run(() =>
        {
            using (var usage = new UsageStore(usagePath)) usage.SetSync(false);
            using var devices = new DeviceStore(devicesPath);
            devices.Clear();
        });
        await host.History(h => { h.SetSync(false); return true; });
        (settings.On, settings.Leaving, Code, HasLoadedDevices, Problem, Devices, Removed) = (false, false, null, false, null, [], []);
        host.SaveSettings();
        Updated();
    }

    public async Task Rename(string name)
    {
        var trimmed = name.Trim();
        if (trimmed.Length == 0 && IsOn) return;
        settings.Name = trimmed;
        host.SaveSettings();
        DeviceNameChanged?.Invoke();
        if (session is not { } s) return;
        // 端口不变，别的机器记着的地址还能用；断开它们，重新连上时就知道新名字了。
        if (s.Announcement is { } old) { s.Announcement = null; await old.Stop(); }
        if (s == session) Announce(s);
        lock (s.Served) foreach (var connection in s.Served.Keys) connection.Dispose();
    }

    public async Task Stop()
    {
        if (session is not { } s) return;
        (session, Port) = (null, null);
        s.Stop.Cancel();
        s.Browser?.Stop();
        s.Puller?.Stop();
        s.Listener?.Dispose();
        lock (s.Served) foreach (var connection in s.Served.Keys) connection.Dispose();
        if (s.Announcement is { } announcement) await announcement.Stop();
    }

    async Task Run(SyncCode code)
    {
        (Code, Problem) = (code, null);
        var s = session = new(new(code));
        await Task.Run(() => { using var usage = new UsageStore(usagePath); usage.SetSync(true); });
        await host.History(h => { h.SetSync(true); return true; });
        await Task.Run(Reload);
        if (s != session) return; // 期间退出或又换了码
        if (!HoldsPort) OpenPort(s);
        // 停下以后才写完的一次拉取，不能再改这里的列表。
        s.Puller = new(me, s.Group, devicesPath, Hello, () => { if (s == session) Changed?.Invoke(); }, () => { if (s == session) Reload(); }, () => { if (s == session) Updated(); });
        s.Puller.Start(Devices, Removed.Keys, await Task.Run(LastAddresses));
        Browse(s);
    }

    void OpenPort(Session s)
    {
        s.Listener = Listen(settings.Port);
        Port = ((IPEndPoint)s.Listener.LocalEndPoint!).Port;
        if (settings.Port != Port) { settings.Port = Port.Value; host.SaveSettings(); }
        _ = Task.Run(() => Accept(s));
        Announce(s);
    }

    /// 已经在监听的不停。同步正在打开时，由 `Run` 看着办。
    public void HoldPort(bool hold)
    {
        HoldsPort = hold;
        if (hold || session is not { Listener: null, Puller: not null } s) return;
        try { OpenPort(s); }
        catch (SocketException e) { Problem = Msg.From(e); }
    }

    void Browse(Session s)
    {
        if (!discovers) return;
        try { s.Browser = new(Service, s.Puller!.Discovered); }
        catch (System.ComponentModel.Win32Exception e) { Problem = Msg.Of("error.sync.network", ("reason", e.Message)); }
    }

    Dictionary<string, string> LastAddresses() { using var devices = new DeviceStore(devicesPath); return devices.LastAddresses(); }
    void Reload() { using var devices = new DeviceStore(devicesPath); (Devices, Removed, HasLoadedDevices) = (devices.Devices(), devices.Removed(), true); }

    SyncHello Hello() => new(me, SyncLimits.Clipped(SyncDeviceName), "windows", app, DateTimeOffset.UtcNow.Ms());

    // MARK: 别的机器

    /// 停止往来并删掉它的数据。对方仍有同步码，要让它连不上就换码。
    public async Task Remove(string id)
    {
        if (!HasLoadedDevices && session is null) return;
        var name = Devices.Find(d => d.Id == id)?.Title ?? Connected.Find(c => c.Id == id)?.Name ?? id;
        session?.Puller?.Remove(id);
        await Task.Run(() => { using (var devices = new DeviceStore(devicesPath)) devices.Remove(id, name); Reload(); });
        if (session is { } s) lock (s.Served) foreach (var (connection, hello) in s.Served) if (hello?.Id == id) connection.Dispose();
        Updated();
    }

    public async Task Restore(string id)
    {
        var address = await Task.Run(() => { using var devices = new DeviceStore(devicesPath); return devices.Restore(id); });
        await Task.Run(Reload);
        session?.Puller?.Restore(id, address, (await Task.Run(LastAddresses)).GetValueOrDefault(id));
        Updated();
    }

    /// 只改本机上显示的名字；留空就用对方报的。
    public async Task Rename(string id, string name)
    {
        await Task.Run(() => { using (var devices = new DeviceStore(devicesPath)) devices.Rename(id, name.Trim() is { Length: > 0 } alias ? alias : null); Reload(); });
        Updated();
    }

    /// 手动输入的“地址:端口”。格式不对返回 false。
    public bool Connect(string address) => session?.Puller?.Connect(address.Trim()) == true;
    public void Forget(string address) { session?.Puller?.Forget(address); Changed?.Invoke(); }
    /// 打开面板时：不等下一轮，马上拉。
    public void PullNow() => session?.Puller?.PullNow();

    /// 端口被占了，或者被系统保留了，才换一个。
    static Socket Listen(int port)
    {
        var listener = new Socket(AddressFamily.InterNetworkV6, SocketType.Stream, ProtocolType.Tcp) { DualMode = true };
        try
        {
            listener.Bind(new IPEndPoint(IPAddress.IPv6Any, port));
            listener.Listen();
            return listener;
        }
        catch (SocketException e) when (port != 0 && e.SocketErrorCode is SocketError.AddressAlreadyInUse or SocketError.AccessDenied) { listener.Dispose(); return Listen(0); }
        catch { listener.Dispose(); throw; }
    }

    async void Announce(Session s)
    {
        if (!discovers || Port is not { } port) return;
        try
        {
            s.Announcement = new(SyncLimits.Clipped(SyncDeviceName), Service, (ushort)port, ("v", $"{SyncLimits.Version}"), ("id", me), ("g", s.Group.Tag));
            await s.Announcement.Registered();
        }
        catch (System.ComponentModel.Win32Exception e) when (s == session) { Problem = Msg.Of("error.sync.network", ("reason", e.Message)); Changed?.Invoke(); }
    }

    static bool Expected(Exception e) => e is MsgException or SocketException or Microsoft.Data.Sqlite.SqliteException or IOException or UnauthorizedAccessException;

    // MARK: 回复别人的拉取

    async Task Accept(Session s)
    {
        while (!s.Stop.IsCancellationRequested)
        {
            Socket socket;
            try { socket = await s.Listener!.AcceptAsync(s.Stop.Token); }
            catch (SocketException) when (!s.Stop.IsCancellationRequested) { continue; } // 对方在接起来之前就断开了
            catch (Exception e) when (e is OperationCanceledException or ObjectDisposedException or SocketException) { return; }
            var connection = new SyncConnection(socket);
            bool accepted;
            lock (s.Served) if (accepted = !s.Stop.IsCancellationRequested && s.Served.Values.Count(h => h is null) < MaxUnverified) s.Served[connection] = null;
            if (accepted) _ = Task.Run(() => Serve(s, connection)); else connection.Dispose();
        }
    }

    async Task Serve(Session s, SyncConnection connection)
    {
        var stop = s.Stop.Token;
        try
        {
            SyncHello hello;
            using (var limit = CancellationTokenSource.CreateLinkedTokenSource(stop))
            {
                limit.CancelAfter(Handshake);
                await connection.Open(s.Group, client: false, limit.Token);
                hello = SyncJson.Read(await connection.Receive(limit.Token)).Hello is { IsValid: true } h ? h : throw SyncException.Invalid("hello");
            }
            if (hello.V != SyncLimits.Version) { await Send(new() { Error = "version", V = SyncLimits.Version }); return; }
            if (hello.Id == me || IsRemoved(hello.Id)) { await Send(new() { Error = "removed" }); return; }
            lock (s.Served) s.Served[connection] = hello;
            await Send(new() { Hello = Hello() });
            Changed?.Invoke();
            while (SyncJson.Read(await connection.Receive(stop)).Pull is { } pull) await connection.Send(await Reply(hello.Id, pull), stop);
        }
        // 码不对、对方关机或断网都会走到这里。拉取由对方发起，对方会显示原因，本机不用管。
        catch (Exception e) when (Expected(e) || e is OperationCanceledException or ObjectDisposedException) { }
        finally
        {
            connection.Dispose();
            bool verified;
            lock (s.Served) verified = s.Served.Remove(connection, out var hello) && hello is not null;
            if (verified) Changed?.Invoke();
        }

        Task Send(SyncMessage message) => connection.Send(SyncJson.Encode(message), stop);
    }

    bool IsRemoved(string device) { using var devices = new DeviceStore(devicesPath); return devices.IsRemoved(device); }

    /// 先取状态，再查用量：状态里写明的统计时间之前的请求，一定都已经在后面查的行里。每次都查已移除名单，免得漏掉正在握手的连接。
    internal async Task<byte[]> Reply(string device, SyncPull pull)
    {
        if (IsRemoved(device)) throw SyncException.Removed;
        var (state, hash) = (await host.State()).Encoded();
        SyncPage usagePage;
        using (var usage = new UsageStore(usagePath)) usagePage = usage.SyncPage(device, pull.Usage, me);
        var historyPage = await host.History(h => h.SyncPage(device, pull.History, me));
        return SyncJson.Reply(hash, hash == pull.State ? null : state, usagePage, historyPage);
    }
}
