import Foundation
import Network
import Observation

/// 局域网同步的总开关和调度：每台同组的机器各有一个循环，连上后每 30 秒拉一次它的变化。
@MainActor
@Observable
final class SyncCenter {
    enum Link: Equatable {
        case connecting
        case online
        case failed(LocalizedMessage)
    }

    static let pullInterval: TimeInterval = 30
    /// 同时最多有几条还没验证通过的连接。
    static let maxUnverified = 8
    private static let enabledKey = "pb.sync.enabled"
    private static let nameKey = "pb.sync.name"
    private static let portKey = "pb.sync.port"
    /// 正在退出：没清理完就关了应用的话，下次启动接着清，不再联网。
    private static let leavingKey = "pb.sync.leaving"

    private(set) var isOn: Bool
    private(set) var code: SyncCode?
    /// 已从本机同步库加载过设备列表。启动失败未加载完成时为 false。
    private(set) var hasLoadedDevices = false
    /// 同步过的机器，按设备 ID 排。
    private(set) var devices: [SyncDevice] = []
    private(set) var removed: [String: String] = [:]
    /// 每台的连接状态，键是设备 ID；不在里面表示没有发现它。
    private(set) var links: [String: Link] = [:]
    /// 手动输入、还没连通过的地址。
    private(set) var addresses: [String: Link] = [:]
    /// 监听、发现或本机的库出了问题。
    private(set) var problem: LocalizedMessage?
    var deviceName: String {
        didSet {
            defaults.set(deviceName, forKey: Self.nameKey)
            // 端口不变，别的机器记着的地址还能用；断开它们，重新连上时就知道新名字了。
            network.rename(syncDeviceName)
            for entry in served.values { entry.connection.cancel() }
            onDeviceNameChange?()
        }
    }

    let me: String
    /// 收到了别的机器的新数据，或者设备列表变了。
    var onChange: (() -> Void)?
    /// 仅本机名称变更（不触发设备列表增删与手动归卡清理）。
    var onDeviceNameChange: (() -> Void)?
    /// 取本机要发出去的状态。
    var localState: (() -> SyncState)?

    private let defaults: UserDefaults
    private let usageURL: URL
    private let devicesURL: URL
    private let history: QuotaHistoryStore
    private let secrets: any SyncCodeStorage
    private let discovers: Bool
    private var data: SyncData?
    /// 正在打开。退出、换码可能同时要用，不能各开一份。
    private var opening: Task<SyncData, any Error>?
    private var network = SyncNetwork()
    private var group: SyncGroup?
    /// 每次停下加一：之前开始的启动做到一半，不能再联网。
    private var generation = 0
    /// 自动发现的，键是设备 ID。
    private var endpoints: [String: NWEndpoint] = [:]
    /// 手动输入、已经知道是哪台机器的地址，键是设备 ID。
    private var known: [String: String] = [:]
    /// 上次连上时的地址，键是设备 ID。对方的广播收不到时靠它；移除一台时留着，恢复后接着用。
    private var last: [String: String] = [:]
    /// 每台机器只有一个拉取循环，键是设备 ID；还不知道是谁的手动地址各有一个探测循环，键是地址。
    private var tasks: [String: Task<Void, Never>] = [:]
    private var served: [ObjectIdentifier: (connection: SyncConnection, device: String?, isWindows: Bool)] = [:]
    /// 睡着等下一轮的循环，提前叫醒用。
    private var sleepers: [String: CheckedContinuation<Void, Never>] = [:]

    init(
        me: String = SyncID.thisDevice, defaults: UserDefaults = .standard, secrets: any SyncCodeStorage = KeychainSyncCode(),
        usageURL: URL, devicesURL: URL, history: QuotaHistoryStore, discovers: Bool = true
    ) {
        self.me = me
        self.defaults = defaults
        self.secrets = secrets
        self.usageURL = usageURL
        self.devicesURL = devicesURL
        self.history = history
        self.discovers = discovers
        isOn = defaults.bool(forKey: Self.enabledKey)
        deviceName = defaults.string(forKey: Self.nameKey) ?? Self.defaultDeviceName
    }

    static var defaultDeviceName: String { Host.current().localizedName ?? "Mac" }

    /// 同步广播和握手用的非空名称；单机清空名称只影响 status.json，不向对端发空名。
    private var syncDeviceName: String {
        let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return SyncLimits.clipped(trimmed.isEmpty ? Self.defaultDeviceName : trimmed)
    }

    // MARK: - 打开、换码、退出

    /// 启动时：上次开着就接着同步。
    func resume() async {
        guard isOn else { return }
        do {
            if defaults.bool(forKey: Self.leavingKey) { return try await leave() }
            guard let code = try secrets.read() else { throw SyncError.invalid("code") }
            try await run(code)
        } catch {
            problem = LocalizedMessage(error)
        }
    }

    /// 打开同步，或者换一个码。换码时先断开所有连接、作废正在进行的拉取，已经收到的数据保留。
    func join(_ code: SyncCode) async throws {
        stop()
        await data?.invalidate()
        try secrets.save(code)
        isOn = true
        if deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { deviceName = Self.defaultDeviceName }
        defaults.set(true, forKey: Self.enabledKey)
        defaults.removeObject(forKey: Self.leavingKey)
        try await run(code)
    }

    /// 数据清干净了才算退出；中途失败时仍是打开的，可以再退一次。
    func leave() async throws {
        stop()
        defaults.set(true, forKey: Self.leavingKey)
        try secrets.delete()
        try await openData().leave()
        defaults.removeObject(forKey: Self.leavingKey)
        isOn = false
        defaults.set(false, forKey: Self.enabledKey)
        code = nil
        hasLoadedDevices = false
        (devices, removed, problem) = ([], [:], nil)
        onChange?()
    }

    private func run(_ code: SyncCode) async throws {
        self.code = code
        problem = nil
        let mine = generation
        let data = try await openData()
        guard mine == generation else { return } // 打开期间退出或又换了码
        try await data.enable()
        let list = try await data.list(), last = try await data.lastAddresses()
        guard mine == generation else { return } // 期间退出或又换了码
        self.last = last
        show(list, hasNews: true)
        restart()
    }

    private func openData() async throws -> SyncData {
        if let data { return data }
        let task = opening ?? Task {
            defer { opening = nil } // 失败了下次重新打开
            let opened = try await SyncData.open(me: me, usageURL: usageURL, devicesURL: devicesURL, history: history)
            data = opened
            return opened
        }
        opening = task
        return try await task.value
    }

    /// 重新监听和发现。
    private func restart() {
        guard let code else { return }
        stop()
        let group = SyncGroup(code), network = SyncNetwork()
        self.group = group
        self.network = network
        network.onListening = { [defaults] in defaults.set(Int($0), forKey: Self.portKey) }
        network.onProblem = { [weak self] in self?.problem = $0 }
        network.onConnection = { [weak self] connection in self?.serve(SyncConnection(connection)) }
        network.onPeers = { [weak self] in self?.discovered($0) }
        do {
            try network.start(me: me, name: syncDeviceName, group: group, port: UInt16(exactly: defaults.integer(forKey: Self.portKey)), discovers: discovers)
        } catch {
            problem = LocalizedMessage(error)
        }
        for device in devices { follow(device.id, address: device.address) }
    }

    private func stop() {
        generation += 1
        network.stop()
        for task in tasks.values { task.cancel() }
        for entry in served.values { entry.connection.cancel() }
        for sleeper in sleepers.values { sleeper.resume() }
        (tasks, served, sleepers, endpoints, links, addresses, known, group) = ([:], [:], [:], [:], [:], [:], [:], nil)
    }

    /// 本机监听的端口，手动输入地址时要告诉另一台。
    var port: UInt16? { network.port }

    // MARK: - 设备

    private func reload() async throws {
        if let data { show(try await data.list(), hasNews: true) }
    }

    /// `hasNews`：只是又同步了一次、内容没变时为 false，不用重新合计用量。
    func show(_ list: (devices: [SyncDevice], removed: [String: String]), hasNews: Bool) {
        hasLoadedDevices = true
        (devices, removed) = list
        if hasNews { onChange?() }
    }

    /// 停止往来并删掉它的数据。对方仍有同步码，要让它连不上就换码。
    func remove(_ id: String) async throws {
        // 先记下来：删数据期间连上来的也要拒绝。
        removed[id] = devices.first { $0.id == id }?.title
        cancel(id)
        known[id] = nil
        for entry in served.values where entry.device == id { entry.connection.cancel() }
        links[id] = nil
        try await data?.remove(id)
        try await reload()
    }

    func restore(_ id: String) async throws {
        let address = try await data?.restore(id)
        try await reload()
        follow(id, address: address)
    }

    func rename(_ id: String, to name: String) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        try await data?.rename(id, to: name.isEmpty ? nil : name)
        try await reload()
    }

    /// 手动输入的“地址:端口”。
    func connect(to address: String) {
        guard let endpoint = Self.endpoint(address), tasks[address] == nil else { return }
        addresses[address] = .connecting
        tasks[address] = Task { await probe(address, endpoint) }
    }

    func forget(address: String) {
        cancel(address)
        addresses[address] = nil
    }

    private func cancel(_ key: String) {
        tasks.removeValue(forKey: key)?.cancel()
        sleepers.removeValue(forKey: key)?.resume()
    }

    static func endpoint(_ address: String) -> NWEndpoint? {
        guard let colon = address.lastIndex(of: ":"), let port = UInt16(address[address.index(after: colon)...]), port > 0 else { return nil }
        let host = address[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        return host.isEmpty ? nil : .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
    }

    // MARK: - 拉取

    /// 打开面板、刚唤醒时：不等下一轮，马上拉。
    func pullNow() {
        let waiting = sleepers
        sleepers = [:]
        for sleeper in waiting.values { sleeper.resume() }
    }

    /// 局域网上现在有哪些同组的机器：设备 ID → 地址。
    func discovered(_ found: [String: NWEndpoint]) {
        let changed = found.filter { endpoints[$0.key] != $0.value }.keys
        endpoints = found
        for id in found.keys { follow(id) }
        // 对方重新启动后端口或名字会变：叫醒正在等着重试的循环。
        for id in changed { sleepers.removeValue(forKey: id)?.resume() }
    }

    /// 跟着一台机器。已经在跟着时，新地址只是多一个可以试的，叫醒它马上试。
    private func follow(_ id: String, address: String? = nil) {
        guard removed[id] == nil else { return }
        if let address { known[id] = address }
        if tasks[id] == nil {
            links[id] = .connecting
            tasks[id] = Task { await pull(id) }
        } else if address != nil, links[id] != .online {
            sleepers.removeValue(forKey: id)?.resume()
        }
    }

    /// 一直试一个手动输入的地址，直到知道它是哪台机器，再交给那台机器的循环。
    private func probe(_ address: String, _ endpoint: NWEndpoint) async {
        while !Task.isCancelled {
            do {
                let (connection, peer) = try await open(endpoint)
                connection.cancel()
                guard !Task.isCancelled else { return }
                guard peer.hello.id != me, removed[peer.hello.id] == nil else { throw SyncError.refused("removed") }
                (tasks[address], addresses[address]) = (nil, nil)
                return follow(peer.hello.id, address: address)
            } catch {
                guard !Task.isCancelled else { return }
                addresses[address] = .failed(Self.describe(error))
            }
            await sleep(address)
        }
    }

    /// 可以试的地址，按这个顺序。
    private enum Route: CaseIterable { case discovered, last, manual }

    private func endpoint(of id: String, by route: Route) -> NWEndpoint? {
        switch route {
        case .discovered: endpoints[id]
        case .last: last[id].flatMap(Self.endpoint)
        case .manual: known[id] == last[id] ? nil : known[id].flatMap(Self.endpoint) // 一样就不用再试一遍
        }
    }

    /// 每轮把能试的地址依次试一遍，直到一个都没有。连上过又断开的马上再试一次，其余每 30 秒一次：
    /// 对方的广播可能收不到，系统再次查询的间隔会越来越长，不能只等它。
    private func pull(_ id: String) async {
        var retriedAt = Date.distantPast
        while !Task.isCancelled {
            guard endpoints[id] != nil || last[id] != nil || known[id] != nil else {
                (tasks[id], links[id]) = (nil, nil)
                return
            }
            var dropped = false
            for route in Route.allCases where !dropped {
                // 现取：试前一个的时候地址可能变了。
                guard let endpoint = endpoint(of: id, by: route) else { continue }
                do {
                    try await exchange(with: id, at: endpoint, by: route)
                } catch {
                    guard !Task.isCancelled else { return }
                    dropped = links[id] == .online
                    // 只剩上次的地址可试时，对方多半是关着，算离线，不算出错。
                    links[id] = endpoints[id] == nil && known[id] == nil && error as? SyncError != .firewall ? nil : .failed(Self.describe(error))
                }
            }
            // 刚马上重试过又断了，就照常等，免得一直连了又断。
            if dropped, Date().timeIntervalSince(retriedAt) > Self.pullInterval {
                retriedAt = Date()
                continue
            }
            await sleep(id)
        }
    }

    private struct Peer {
        let hello: SyncHello
        /// 对方的时钟减本机的，收到 hello 时算一次。
        let clockOffset: TimeInterval
    }

    /// 连上并互相确认身份。
    private func open(_ endpoint: NWEndpoint) async throws -> (connection: SyncConnection, peer: Peer) {
        guard let group else { throw SyncError.closed }
        let connection = SyncConnection(NWConnection(to: endpoint, using: SyncConnection.parameters()))
        do {
            let hello = try await connection.within(SyncConnection.handshakeTimeout) {
                try await connection.open(group, isClient: true)
                try await connection.send(SyncMessage(hello: self.hello()))
                return try Self.checked(await connection.receive(SyncMessage.self))
            }
            return (connection, Peer(hello: hello, clockOffset: Double(hello.now - Date().milliseconds) / 1000))
        } catch {
            connection.cancel()
            throw error
        }
    }

    /// 有没有一台 Windows 正连着我们、从这里拉数据。
    private func isServingWindows(_ id: String) -> Bool { served.values.contains { $0.device == id && $0.isWindows } }

    /// 连上并一直拉，直到出错。
    private func exchange(with id: String, at endpoint: NWEndpoint, by route: Route) async throws {
        guard let data else { throw SyncError.closed }
        let manual = known[id], wasServing = isServingWindows(id), connection: SyncConnection, peer: Peer
        do {
            (connection, peer) = try await open(endpoint)
        } catch SyncError.timeout where wasServing && isServingWindows(id) {
            throw SyncError.firewall // 从头到尾它都连着我们，说明它开着、网络也通
        }
        defer { connection.cancel() }
        guard peer.hello.id == id else {
            // 这个地址现在是另一台机器的。
            switch route {
            case .discovered: break
            case .last:
                last[id] = nil
                try await data.forgetLastAddress(of: id)
            case .manual:
                if known[id] == manual { known[id] = nil } // 期间可能又输入了新的
                if peer.hello.id != me { follow(peer.hello.id, address: manual) }
            }
            throw SyncError.closed
        }
        let reached = connection.address
        while !Task.isCancelled {
            let (ticket, pull) = try await data.begin(id)
            var batch = SyncBatch(from: pull)
            while true {
                let request = batch.pull
                let reply = try await connection.within(SyncConnection.replyTimeout) {
                    try await connection.send(SyncMessage(pull: request))
                    return try await connection.receive(SyncReply.self)
                }
                try batch.add(reply)
                if !reply.usage.more && !reply.history.more { break }
            }
            try Task.checkCancellation()
            try await data.apply(batch, from: peer.hello, clockOffset: peer.clockOffset, address: known[id], lastAddress: reached, ticket: ticket)
            let list = try await data.list()
            try Task.checkCancellation()
            if let reached { last[id] = reached }
            let cameOnline = links[id] != .online
            links[id] = .online
            show(list, hasNews: cameOnline || batch.hasNews)
            await sleep(id)
        }
    }

    private func sleep(_ key: String) async {
        guard !Task.isCancelled else { return }
        let timer = Task {
            try await Task.sleep(for: .seconds(Self.pullInterval))
            sleepers.removeValue(forKey: key)?.resume()
        }
        await withCheckedContinuation { sleepers[key] = $0 }
        timer.cancel()
    }

    // MARK: - 回复别人的拉取

    private func hello() -> SyncHello {
        SyncHello(id: me, name: syncDeviceName, os: "macos", app: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
                  now: Date().milliseconds)
    }

    private static func checked(_ message: SyncMessage) throws -> SyncHello {
        if let reason = message.error { throw reason == "version" ? SyncError.version(message.v ?? 0) : SyncError.refused(reason) }
        guard let hello = message.hello, hello.isValid else { throw SyncError.invalid("hello") }
        guard hello.v == SyncLimits.version else { throw SyncError.version(hello.v) }
        return hello
    }

    private func serve(_ connection: SyncConnection) {
        guard let group, let data, served.values.filter({ $0.device == nil }).count < Self.maxUnverified else { return connection.cancel() }
        let key = ObjectIdentifier(connection)
        served[key] = (connection, nil, false)
        Task {
            defer {
                connection.cancel()
                served[key] = nil
            }
            do {
                let hello = try await connection.within(SyncConnection.handshakeTimeout) {
                    try await connection.open(group, isClient: false)
                    let message = try await connection.receive(SyncMessage.self)
                    guard let hello = message.hello, hello.isValid else { throw SyncError.invalid("hello") }
                    return hello
                }
                guard hello.v == SyncLimits.version else { return try await connection.send(SyncMessage(error: "version", v: SyncLimits.version)) }
                guard hello.id != me, removed[hello.id] == nil else { return try await connection.send(SyncMessage(error: "removed")) }
                guard served[key] != nil else { return } // 期间换了码或退出了
                served[key] = (connection, hello.id, hello.os == "windows")
                try await connection.send(SyncMessage(hello: self.hello()))
                while let pull = try await connection.receive(SyncMessage.self).pull, let state = localState?() {
                    try await connection.send(data.reply(to: hello.id, pull, state: state))
                }
            } catch {
                // 码不对、对方关机或断网都会走到这里。拉取由对方发起，对方会显示原因，本机不用管。
            }
        }
    }

    static func describe(_ error: any Error) -> LocalizedMessage {
        (error as? NWError).map(SyncNetwork.describe) ?? LocalizedMessage(error)
    }
}

// MARK: - 同步码存在哪里

protocol SyncCodeStorage: Sendable {
    func read() throws -> SyncCode?
    func save(_ code: SyncCode) throws
    func delete() throws
}

/// 存在本机钥匙串里，和用户填的 API key 用同一套读写。
struct KeychainSyncCode: SyncCodeStorage {
    private static let account = "sync-code"

    func read() throws -> SyncCode? { try SecretStore.read(account: Self.account).flatMap(SyncCode.init) }
    func save(_ code: SyncCode) throws { try SecretStore.save(code.text, account: Self.account) }
    func delete() throws { try SecretStore.delete(account: Self.account) }
}
