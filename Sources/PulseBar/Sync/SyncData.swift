import CryptoKit
import Foundation

/// 同步要读写的几个库。移除、换码和写入都在这里排队，晚到的拉取不会把删掉的数据写回来。
actor SyncData {
    let me: String
    private let usage: UsageStore
    private let history: QuotaHistoryStore
    private let devices: DeviceStore
    /// 换码、退出时加一。
    private var epoch = 0
    /// 每台机器最近一次拉取的编号；移除它时也加一。
    private var pulls: [String: Int] = [:]

    /// 一次拉取开始时的凭证，提交前核对：之后又开始了一次、移除了它、换了码或退出了，这次的就不能写。
    struct Ticket: Equatable, Sendable { let epoch: Int, pull: Int }

    init(me: String, usageURL: URL, devicesURL: URL, history: QuotaHistoryStore) throws {
        self.me = me
        self.history = history
        usage = try UsageStore(url: usageURL)
        devices = try DeviceStore(url: devicesURL)
    }

    /// 旧库第一次打开要建索引、登记全部明细，几十万条时要半秒以上，不能占着主线程。
    nonisolated static func open(me: String, usageURL: URL, devicesURL: URL, history: QuotaHistoryStore) async throws -> SyncData {
        try SyncData(me: me, usageURL: usageURL, devicesURL: devicesURL, history: history)
    }

    func enable() async throws {
        try usage.setSync(enabled: true)
        try await history.setSync(enabled: true)
    }

    /// 退出：别的机器的数据、登记的变化都删掉。
    func leave() async throws {
        epoch += 1
        try usage.setSync(enabled: false)
        try await history.setSync(enabled: false)
        try devices.clear()
    }

    func invalidate() { epoch += 1 }

    // MARK: - 回复别人

    static func hash(_ state: SyncState) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return SHA256.hash(data: try encoder.encode(state)).map { String(format: "%02x", $0) }.joined()
    }

    /// `state` 由调用方先取好：它写明的统计时间之前的请求，一定都已经在后面查的行里。
    func reply(to device: String, _ pull: SyncPull, state: SyncState) async throws -> SyncReply {
        guard try !devices.isRemoved(device) else { throw SyncError.refused("removed") }
        let hash = try Self.hash(state)
        let usagePage = try usage.syncPage(for: device, after: pull.usage, me: me)
        return SyncReply(stateHash: hash, state: hash == pull.state ? nil : state, usage: usagePage,
                         history: try await history.syncPage(for: device, after: pull.history, me: me))
    }

    // MARK: - 收别人的

    func begin(_ device: String) throws -> (ticket: Ticket, pull: SyncPull) {
        guard try !devices.isRemoved(device) else { throw SyncError.refused("removed") }
        pulls[device, default: 0] += 1
        return (Ticket(epoch: epoch, pull: pulls[device]!), try devices.nextPull(from: device))
    }

    func apply(_ batch: SyncBatch, from hello: SyncHello, clockOffset: TimeInterval, address: String?, lastAddress: String? = nil, ticket: Ticket, now: Date = Date()) throws {
        let current = Ticket(epoch: epoch, pull: pulls[hello.id, default: 0])
        try devices.apply(batch, from: hello, clockOffset: clockOffset, address: address, lastAddress: lastAddress, now: now) { current == ticket }
    }

    // MARK: - 设备

    func list() throws -> (devices: [SyncDevice], removed: [String: String]) {
        (try devices.devices(), Dictionary(uniqueKeysWithValues: try devices.removedDevices().map { ($0.id, $0.name) }))
    }

    func remove(_ device: String) throws {
        pulls[device, default: 0] += 1
        try devices.remove(device)
    }

    func restore(_ device: String) throws -> String? { try devices.restore(device) }
    func rename(_ device: String, to alias: String?) throws { try devices.rename(device, to: alias) }
    func lastAddresses() throws -> [String: String] { try devices.lastAddresses() }
    func forgetLastAddress(of device: String) throws { try devices.forgetLastAddress(of: device) }
}
