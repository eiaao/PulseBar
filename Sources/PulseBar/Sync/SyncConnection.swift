import Foundation
import Network

/// 一条到另一台机器的加密连接，见协议第三节。
final class SyncConnection: @unchecked Sendable {
    /// 握手和第一条消息要在这个时间内完成。
    static let handshakeTimeout: TimeInterval = 10
    /// 一页回复最多等多久。
    static let replyTimeout: TimeInterval = 60
    static let queue = DispatchQueue(label: "com.local.pulsebar.sync", qos: .utility)

    private let connection: NWConnection
    private var cipher: SyncCipher?

    init(_ connection: NWConnection) { self.connection = connection }

    /// 必须绕过系统代理：代理会接走连接，显示已连上而对方收不到。
    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        // 对方合上盖子时不会断开连接，靠它发现。
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.preferNoProxies = true
        return parameters
    }

    func cancel() { connection.cancel() }

    /// 实际连上的“地址:端口”；本地链路地址带着网卡名，例如 `[fe80::1%en0]:52000`。
    var address: String? {
        guard case let .hostPort(host, port) = connection.currentPath?.remoteEndpoint else { return nil }
        return if case .ipv6 = host { "[\(host)]:\(port)" } else { "\(host):\(port)" }
    }

    /// 连上并完成握手。
    func open(_ group: SyncGroup, isClient: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            nonisolated(unsafe) var waiting: CheckedContinuation<Void, any Error>? = continuation // 只在 queue 上读写
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: waiting?.resume()
                case let .failed(error): waiting?.resume(throwing: error)
                case .cancelled: waiting?.resume(throwing: SyncError.closed)
                default: return // 地址暂时不通时会停在 waiting，由外面的超时结束
                }
                waiting = nil
            }
            connection.start(queue: Self.queue)
        }
        let mine = SyncCipher.greeting()
        if isClient { try await write(mine) }
        let theirs = try await read(SyncCipher.greetingLength)
        cipher = try SyncCipher(group: group, mine: mine, theirs: theirs, isClient: isClient)
        if !isClient { try await write(mine) }
    }

    func send(_ message: some Encodable) async throws {
        try await write(cipher!.seal(JSONEncoder().encode(message))) // `open` 之后才会发
    }

    func receive<T: Decodable>(_ type: T.Type) async throws -> T {
        let length = try await read(4), body = try await read(SyncCipher.bodyLength(length))
        let plain = try cipher!.open(length: length, body: body)
        do {
            return try JSONDecoder().decode(T.self, from: plain)
        } catch let error as DecodingError {
            // 对方可能回的是 `{"error":…}`。
            if let reply = try? JSONDecoder().decode(SyncMessage.self, from: plain), let reason = reply.error {
                throw reason == "version" ? SyncError.version(reply.v ?? 0) : SyncError.refused(reason)
            }
            throw SyncError.invalid(Self.field(error))
        }
    }

    /// 到时间就关掉连接，正在等的读写随之失败。
    func within<T>(_ seconds: TimeInterval, _ work: () async throws -> T) async throws -> T {
        let expired = Expiry()
        let timer = DispatchWorkItem { [connection] in
            expired.set()
            connection.cancel()
        }
        Self.queue.asyncAfter(deadline: .now() + seconds, execute: timer)
        defer { timer.cancel() }
        do {
            return try await withTaskCancellationHandler { try await work() } onCancel: { connection.cancel() }
        } catch {
            throw expired.isSet ? SyncError.timeout : error
        }
    }

    private final class Expiry: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private static func field(_ error: DecodingError) -> String {
        let context: DecodingError.Context? = switch error {
        case let .keyNotFound(_, context), let .typeMismatch(_, context), let .valueNotFound(_, context), let .dataCorrupted(context): context
        @unknown default: nil
        }
        return context?.codingPath.first { $0.intValue == nil }?.stringValue ?? "JSON"
    }

    private func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func read(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let data, data.count == count { continuation.resume(returning: data) } else { continuation.resume(throwing: error ?? SyncError.closed) }
            }
        }
    }
}

/// 监听、广播和发现。只负责找到同组的机器和接进来的连接，不管内容。
@MainActor
final class SyncNetwork {
    static let service = "_pulsebar._tcp"

    /// 发现的机器有变化：设备 ID → 地址。
    var onPeers: (([String: NWEndpoint]) -> Void)?
    /// 开始监听了，端口是多少。
    var onListening: ((UInt16) -> Void)?
    var onConnection: ((NWConnection) -> Void)?
    /// 监听或发现出了问题；nil 表示恢复正常。
    var onProblem: ((LocalizedMessage?) -> Void)?

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var problems: [String: LocalizedMessage] = [:]
    private(set) var port: UInt16?

    /// `discovers`：测试里关掉，不往局域网上广播。
    /// `port`：上次用的端口。别的机器可能手动输入过它，尽量不变；被占了才换一个。
    func start(me: String, name: String, group: SyncGroup, port: UInt16?, discovers: Bool = true) throws {
        try listen(me: me, name: name, group: group, port: port, discovers: discovers)
        if discovers { browse(me: me, group: group) }
    }

    /// 只改广播的名字，端口不变。
    func rename(_ name: String) {
        guard let service = listener?.service else { return }
        listener?.service = NWListener.Service(name: name, type: Self.service, txtRecord: service.txtRecordObject ?? NWTXTRecord())
    }

    private func listen(me: String, name: String, group: SyncGroup, port: UInt16?, discovers: Bool) throws {
        let listener = try port.flatMap(NWEndpoint.Port.init).map { try NWListener(using: SyncConnection.parameters(), on: $0) } ?? NWListener(using: SyncConnection.parameters())
        if discovers { listener.service = NWListener.Service(name: name, type: Self.service, txtRecord: NWTXTRecord(["v": "\(SyncLimits.version)", "id": me, "g": group.tag])) }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in if let self, self.listener != nil { self.onConnection?(connection) } else { connection.cancel() } }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            let actual = listener?.port?.rawValue
            Task { @MainActor in
                guard let self, self.listener === listener else { return }
                switch state {
                case .ready:
                    self.port = actual
                    if let actual { self.onListening?(actual) }
                    self.report("listener", nil)
                case .failed(.posix(.EADDRINUSE)) where port != nil:
                    listener?.cancel()
                    do { try self.listen(me: me, name: name, group: group, port: nil, discovers: discovers) } catch { self.onProblem?(LocalizedMessage(error)) }
                case let .waiting(error), let .failed(error): self.report("listener", error)
                default: break
                }
            }
        }
        self.listener = listener
        listener.start(queue: SyncConnection.queue)
    }

    private func browse(me: String, group: SyncGroup) {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.service, domain: nil), using: SyncConnection.parameters())
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let self, self.browser === browser else { return }
                switch state {
                case .ready: self.report("browser", nil)
                case let .waiting(error), let .failed(error): self.report("browser", error)
                default: break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            var peers: [String: NWEndpoint] = [:]
            for result in results {
                guard case let .bonjour(txt) = result.metadata, let id = txt["id"], id != me, txt["g"] == group.tag, txt["v"] == "\(SyncLimits.version)" else { continue }
                peers[id] = result.endpoint
            }
            Task { @MainActor in if let self, self.browser === browser { self.onPeers?(peers) } }
        }
        self.browser = browser
        browser.start(queue: SyncConnection.queue)
    }

    func stop() {
        listener?.cancel()
        browser?.cancel()
        (listener, browser, port) = (nil, nil, nil)
        problems = [:]
    }

    private func report(_ part: String, _ error: NWError?) {
        problems[part] = error.map(Self.describe)
        onProblem?(problems["listener"] ?? problems["browser"])
    }

    /// 用户没允许“本地网络”时，系统给的是策略拒绝。
    static func describe(_ error: NWError) -> LocalizedMessage {
        if case let .dns(code) = error, code == -65570 { return LocalizedMessage("error.sync.permission") }
        return LocalizedMessage("error.sync.network", ["reason": error.localizedDescription])
    }
}
