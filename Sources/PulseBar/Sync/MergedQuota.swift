import CryptoKit
import Foundation

/// 一张卡来自哪几台机器。没有打开同步，或者还没有别的机器时，卡上没有它。
struct MergedQuota: Equatable {
    struct Device: Equatable, Identifiable {
        let id: String
        let title: String
        let os: String
        let isLocal: Bool
        /// 在线，或者上次同步还不到 30 分钟。
        let isRecent: Bool
    }

    struct OtherProblem: Equatable {
        let device: String
        let reason: LocalizedMessage
    }

    let members: [SyncMember]
    /// 给出显示结果的来源；谁都没读到时为 nil。快照、读取时间都是它的。
    var result: SyncMember?
    /// 它最近一次为什么没读到；读到了为 nil，别的来源失败不写在这里。
    var resultFailure: SyncState.Failure?
    /// `state.error` 是本机哪个来源的：要处理的是它，不一定是卡上排第一的。
    var problemSource: UUID?
    /// 每个来源自己登录的账号（哈希）；读不到的不在里面。
    var accounts: [SyncMember: String] = [:]
    /// 远端给出结果时，同一账号本机最近一次未报错的读数。只供授权导出，不改卡片和同步内容。
    var localReading: ProviderSnapshot?
    /// 本机的在前。
    let devices: [Device]
    /// 额度用的是哪台的结果；用本机的或还没有结果时为 nil。
    let resultDevice: Device?
    /// 读数和它的错误来自哪台，含本机；谁都没读到时是卡上那个错误的来源。
    let readingDevice: Device
    /// 本机读取失败，显示的是别的机器的结果。
    let localProblem: LocalizedMessage?
    /// 结果来自别的机器，而它自己最近一次也没读到。
    var resultProblem: LocalizedMessage?
    /// 其余没读到的来源：不影响正在显示的结果，只在详情页写明是哪台、为什么。
    var otherProblems: [OtherProblem] = []
    /// 过了重置时间的窗口：旧的百分比已经不对，等对方更新。历史仍要按它们显示。
    let expired: [QuotaWindow]
    let links: Set<SyncMember>
    /// `links` 里用户明确选过的。
    var chosenLinks: Set<SyncMember> = []
    /// 归卡用的键，手动合并时让另一张卡归到这里。
    let key: String

    /// 显示的结果来自一台早已离线的机器。
    var isStale: Bool { resultDevice?.isRecent == false }
    var isRemote: Bool { !devices.contains(where: \.isLocal) }
    var deviceNames: String { devices.map(\.title).joined(separator: " · ") }
    /// 悬停时写的：全部机器名；几台里显示的是离线那台的结果时，另起一行说明是哪台。
    @MainActor var originTip: String {
        guard devices.count > 1, isStale, let resultDevice else { return deviceNames }
        return "\(deviceNames)\n\(resultDevice.title) · \(t("devices.offline"))"
    }
    /// 历史要不要和别的机器合并。
    var needsMerge: Bool { isRemote || members.count > 1 }
}

/// 把几台机器的额度来源合成界面上的卡片。
@MainActor
struct QuotaMerger {
    let me: String
    let localName: String
    let devices: [SyncDevice]
    let links: [String: SyncCenter.Link]
    let overrides: [SyncMember: String]
    let now: Date

    /// `locals`：本机的来源；`usageLinks`：它们关联的本机用量来源。
    func entries(_ locals: [QuotaStore.Entry], usageLinks: [UUID: [String]]) -> [QuotaStore.Entry] {
        var sources: [AccountMerge.Source] = []
        var localEntries: [SyncMember: QuotaStore.Entry] = [:]
        var remotes: [SyncMember: SyncState.Source] = [:]
        var chosen: [SyncMember: [SyncMember]] = [:]
        for entry in locals {
            let member = SyncMember(device: me, ref: SyncID.source(device: me, local: entry.id.uuidString)), snapshot = entry.state.snapshot
            localEntries[member] = entry
            let links = (usageLinks[entry.id] ?? []).map { SyncID.source(device: me, local: $0) }
            if entry.source.usageSourceIDs != nil { chosen[member] = links.map { SyncMember(device: me, ref: $0) } }
            sources.append(AccountMerge.Source(
                member: member, provider: entry.source.providerID, account: snapshot?.accountKey, at: snapshot?.fetchedAt.milliseconds, resetsAt: snapshot?.resetsReadAt?.milliseconds,
                title: entry.source.nickname.flatMap { $0.isEmpty ? nil : $0 }, links: links
            ))
        }
        for device in devices {
            for source in device.state?.sources ?? [] where ProviderRegistry.provider(source.provider) != nil {
                let member = SyncMember(device: device.id, ref: source.ref)
                remotes[member] = source
                if source.linksChosen == true { chosen[member] = source.links.map { SyncMember(device: device.id, ref: $0) } }
                sources.append(AccountMerge.Source(member: member, provider: source.provider, account: source.account, at: source.snapshot?.at, resetsAt: source.snapshot?.resetsAt,
                                                   title: source.title, links: source.links))
            }
        }
        let keys = Dictionary(uniqueKeysWithValues: sources.map { ($0.member, overrides[$0.member] ?? AccountMerge.key(for: $0)) })
        let accounts = Dictionary(uniqueKeysWithValues: sources.compactMap { source in source.account.map { (source.member, $0) } })
        let order = Dictionary(uniqueKeysWithValues: locals.enumerated().map { ($1.id, $0) })
        return AccountMerge.cards(sources, local: me, overrides: overrides)
            .map { entry($0, key: keys[$0.members[0]]!, accounts: accounts, localEntries, remotes, chosen) }
            // 本机的保持传进来的次序，别的机器独有的排在后面。
            .enumerated().sorted { (order[$0.element.id] ?? .max, $0.offset) < (order[$1.element.id] ?? .max, $1.offset) }.map(\.element)
    }

    /// 旧版不传到期时间，也不说明百分比是不是占位。
    private func received(_ source: SyncState.Source) -> ProviderSnapshot? {
        var snapshot = source.snapshot?.local
        if let provider = ProviderRegistry.provider(source.provider) { snapshot?.markUnreliable(provider.descriptor) }
        return snapshot
    }

    private func entry(_ card: AccountMerge.Card, key: String, accounts: [SyncMember: String], _ locals: [SyncMember: QuotaStore.Entry], _ remotes: [SyncMember: SyncState.Source],
                       _ chosen: [SyncMember: [SyncMember]]) -> QuotaStore.Entry {
        func failure(_ member: SyncMember) -> SyncState.Failure? { locals[member].map { $0.state.error == nil ? nil : $0.state.failure ?? .other } ?? remotes[member]?.error }
        func problem(_ member: SyncMember) -> LocalizedMessage? { locals[member]?.state.error ?? remotes[member]?.error.map { LocalizedMessage("sync.failure.\($0.rawValue)") } }
        func snapshot(_ member: SyncMember?) -> ProviderSnapshot? { member.flatMap { locals[$0]?.state.snapshot ?? remotes[$0].flatMap(received) } }
        let local = card.members.lazy.compactMap { locals[$0] }.first
        var state = local?.state ?? QuotaStore.SourceState()
        let ids = card.members.reduce(into: [String]()) { if !$0.contains($1.device) { $0.append($1.device) } }
        let devices = ids.map(device), resultDevice = card.result.flatMap { $0.device == me ? nil : device($0.device) }

        var merged = snapshot(card.result)
        if let resets = snapshot(card.resets) { merged?.resetCredits = resets.resetCredits }
        merged?.account = local?.state.snapshot?.account
        var expired: [QuotaWindow] = []
        if resultDevice != nil, let windows = merged?.windows {
            expired = windows.filter { !$0.isExpired(at: now) && $0.resetsAt.map { $0 <= now } ?? false } // 到期的留在卡上写明，等不到重置
            merged!.windows = windows.filter { !expired.contains($0) }
        }
        state.snapshot = merged
        // 错误跟着给出结果的那个来源走；一个结果都没有，才写第一个读不到的原因。
        let resultProblem = card.result.flatMap(problem), failed = card.members.filter { $0 != card.result && problem($0) != nil }
        let localProblem = resultDevice == nil ? nil : local?.state.error
        let blamed = card.result == nil ? failed.first : resultDevice != nil && local != nil ? nil : card.result
        state.error = blamed.flatMap(problem)
        state.failure = blamed.flatMap(failure)
        // 已经在上面写了的不再写一遍。
        let mentioned = card.result == nil ? failed.first : localProblem == nil ? nil : card.members[0]

        var origin = MergedQuota(members: card.members, result: card.result, resultFailure: card.result.flatMap(failure), problemSource: blamed.flatMap { locals[$0]?.id }, accounts: accounts.filter { card.members.contains($0.key) }, devices: devices, resultDevice: resultDevice,
                                 readingDevice: device((card.result ?? failed.first ?? card.members[0]).device), localProblem: localProblem,
                                 resultProblem: resultDevice == nil ? nil : resultProblem,
                                 otherProblems: failed.filter { $0 != mentioned }.map { .init(device: device($0.device).title, reason: problem($0)!) }, expired: expired, links: card.links,
                                 chosenLinks: card.links.intersection(card.members.flatMap { chosen[$0] ?? [] }), key: key)
        if let local {
            // 手动合卡不能证明账号相同，也不能假设排第一的就是提供金额的来源。
            if let result = card.result, let remote = remotes[result], remote.provider == local.source.providerID,
               remote.provider == "codex" || remote.provider == "deepseek",
               let account = remote.account, !account.isEmpty {
                origin.localReading = card.members.compactMap { member -> ProviderSnapshot? in
                    guard let candidate = locals[member], candidate.source.providerID == remote.provider,
                          accounts[member] == account, candidate.readingFailure == nil else { return nil }
                    return candidate.state.snapshot
                }.max { $0.fetchedAt < $1.fetchedAt }
            }
            var source = local.source
            source.nickname = card.title
            return QuotaStore.Entry(source: source, provider: local.provider, state: state, effectiveRefreshMinutes: local.effectiveRefreshMinutes, merged: origin)
        }
        let remote = remotes[card.members[0]]!, provider = ProviderRegistry.provider(remote.provider)!
        let source = QuotaSource(id: Self.id(card.members[0]), providerID: remote.provider, nickname: card.title, regionID: remote.site.isEmpty ? nil : remote.site, options: [:], addedAt: .distantPast)
        return QuotaStore.Entry(source: source, provider: provider, state: state, effectiveRefreshMinutes: 0, merged: origin)
    }

    private func device(_ id: String) -> MergedQuota.Device {
        guard id != me, let device = devices.first(where: { $0.id == id }) else {
            return MergedQuota.Device(id: me, title: localName, os: "macos", isLocal: true, isRecent: true)
        }
        return MergedQuota.Device(id: id, title: device.title, os: device.os, isLocal: false,
                                  isRecent: links[id] == .online || device.syncedAt.map { now.timeIntervalSince($0) < 30 * 60 } ?? false)
    }

    /// 别的机器上的来源在界面里用的 ID：由设备和编号算出，每次都一样。
    static func id(_ member: SyncMember) -> UUID {
        let bytes = Array(SHA256.hash(data: Data("\(member.device) \(member.ref)".utf8)))
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}

// MARK: - 合并后的历史

extension HistoryMerge {
    /// 还原成详情页用的类型。`sources` 已经按需读好。
    static func overview(_ sources: [Source], curves: [String: [QuotaSample]], entryID: UUID, providerID: String, currentWindows: [QuotaWindow], now: Date) -> QuotaHistoryStore.Overview {
        var labels = Dictionary(sources.flatMap(\.cycles).sorted { $0.last < $1.last }.map { ($0.window, $0.label) }, uniquingKeysWith: { $1 })
        for window in currentWindows { labels[window.id] = window.label }
        let windows = Dictionary(sources.flatMap(\.cycles).map { ($0.window, $0.last) }, uniquingKeysWith: max).sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
        return QuotaHistoryStore.overview(windowIDs: windows, currentWindows: currentWindows, now: now) { window in
            // 对方版本较新时，可能发来这一版没有的窗口名。
            let label = labels[window].flatMap { $0.isKnown ? $0 : nil } ?? WindowNaming.label(forDuration: sources.flatMap(\.cycles).last { $0.window == window }?.duration)
            // 和当前窗口一样长短的才算；窗口已经不在了，就看最近一期。
            let duration = currentWindows.first { $0.id == window }.map(\.duration) ?? sources.flatMap(\.cycles).filter { $0.window == window }.max { $0.last < $1.last }?.duration
            return cycles(window, isShort: QuotaHistoryStore.isShortWindow(id: window, duration: duration), sources: sources, curve: curves[window] ?? []).reversed().prefix(QuotaHistoryStore.maxClosedLongCycles + 2).map { cycle in
                QuotaCycleRecord(
                    id: recordID(window, cycle), sourceID: entryID, providerID: providerID, windowID: window, windowLabel: label, duration: cycle.duration,
                    cycleStartAt: cycle.tokens.lowerBound, cycleResetAt: cycle.resetsAt, firstSeenAt: cycle.first, lastSeenAt: cycle.last,
                    lastUsedPercent: cycle.used ?? cycle.total, segmentPeakPercent: cycle.peak, baseUsedPercent: cycle.total - cycle.peak, totalUsedPercent: cycle.total,
                    peakUsedPercent: cycle.peak, resetCardUses: cycle.resets, sampleCount: 1, isClosed: cycle.closed, isIncompleteTail: cycle.incomplete
                )
            }
        }
    }

    /// 行 ID 在不同机器上会相同，用窗口和重置时间认出是哪一期。
    private static func recordID(_ window: String, _ cycle: Cycle) -> Int64 {
        let key = "\(window) \((cycle.resetsAt ?? cycle.first).milliseconds)"
        return Array(SHA256.hash(data: Data(key.utf8))).withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
    }
}
