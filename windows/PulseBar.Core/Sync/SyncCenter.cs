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
sealed class SyncConnection(Socket socket) : IDisposable
{
    readonly NetworkStream stream = new(socket, ownsSocket: true);
    SyncCipher? cipher;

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

/// 局域网同步：监听、广播，回复别的机器的拉取。除了连接，都在调用方的线程上（应用里是界面线程）。
public sealed class SyncCenter(string me, SyncSettings settings, ISyncCodeStorage secrets, string usagePath, string devicesPath, ISyncHost host, string app, bool announces = true)
{
    public const string Service = "_pulsebar._tcp";
    static readonly TimeSpan handshake = TimeSpan.FromSeconds(10);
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
    }

    Session? session;

    public string Me => me;
    public bool IsOn => settings.On;
    public SyncCode? Code { get; private set; }
    /// 监听、广播或本机的库出了问题。
    public Msg? Problem { get; private set; }
    /// 正在监听的端口，手动输入地址时要告诉另一台。
    public int? Port { get; private set; }
    /// 可能在任何线程上触发。
    public event Action? Changed;

    public string DeviceName => string.IsNullOrEmpty(settings.Name) ? Environment.MachineName : settings.Name;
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
        Changed?.Invoke();
    }

    /// 打开同步，或者换一个码。换码时先断开所有连接，已经收到的数据保留。
    public async Task Join(SyncCode code)
    {
        await Stop();
        secrets.Save(code.Text);
        (settings.On, settings.Leaving) = (true, false);
        host.SaveSettings();
        await Run(code);
        Changed?.Invoke();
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
        (settings.On, settings.Leaving, Code, Problem) = (false, false, null, null);
        host.SaveSettings();
        Changed?.Invoke();
    }

    public async Task Rename(string name)
    {
        settings.Name = name;
        host.SaveSettings();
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
        if (s != session) return; // 期间退出或又换了码
        s.Listener = Listen(settings.Port);
        Port = ((IPEndPoint)s.Listener.LocalEndPoint!).Port;
        if (settings.Port != Port) { settings.Port = Port.Value; host.SaveSettings(); }
        _ = Task.Run(() => Accept(s));
        Announce(s);
    }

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
        if (!announces) return;
        try
        {
            s.Announcement = new(SyncLimits.Clipped(DeviceName), Service, (ushort)Port!.Value, ("v", $"{SyncLimits.Version}"), ("id", me), ("g", s.Group.Tag));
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
            // 对方合上盖子时不会断开连接，靠它发现。
            socket.NoDelay = true;
            socket.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, true);
            socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveTime, 30);
            socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveInterval, 10);
            socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveRetryCount, 3);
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
                limit.CancelAfter(handshake);
                await connection.Open(s.Group, client: false, limit.Token);
                hello = SyncJson.Read(await connection.Receive(limit.Token)).Hello is { IsValid: true } h ? h : throw SyncException.Invalid("hello");
            }
            if (hello.V != SyncLimits.Version) { await Send(new() { Error = "version", V = SyncLimits.Version }); return; }
            if (hello.Id == me || IsRemoved(hello.Id)) { await Send(new() { Error = "removed" }); return; }
            lock (s.Served) s.Served[connection] = hello;
            await Send(new() { Hello = new(me, SyncLimits.Clipped(DeviceName), "windows", app, DateTimeOffset.UtcNow.Ms()) });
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
