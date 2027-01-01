import Foundation

/// 本机要告诉别的机器的状态，和收到的状态怎么还原成界面用的类型。
extension SyncState {
    /// `links`：每个额度来源实际关联的用量来源；`asOf`：每个用量来源统计完整到什么时候。都用本机的来源 ID。
    init(
        me: String, scannedAt: Date?, sources: [QuotaSource], states: [UUID: QuotaStore.SourceState], links: [UUID: [String]],
        usage: UsageSourceConfig, asOf: [String: Date]
    ) {
        func ref(_ local: String) -> String { SyncID.source(device: me, local: local) }
        self.init(
            scannedAt: scannedAt?.milliseconds,
            sources: sources.compactMap { source in
                guard let provider = ProviderRegistry.provider(source.providerID) else { return nil }
                let state = states[source.id], title = source.nickname.flatMap { $0.isEmpty ? nil : SyncLimits.clipped($0) }
                return Source(
                    ref: ref(source.id.uuidString), provider: source.providerID,
                    site: provider.descriptor.regions.isEmpty ? "" : provider.descriptor.region(source.regionID)!.id,
                    account: state?.snapshot?.accountKey, title: title, links: (links[source.id] ?? []).map(ref), linksChosen: source.usageSourceIDs == nil ? nil : true,
                    error: state?.error == nil ? nil : state?.failure ?? .other, snapshot: state?.snapshot.map(Snapshot.init)
                )
            }.filter(\.isValid),
            usage: usage.all().map {
                Usage(ref: ref($0.id), kind: $0.kind.rawValue, name: SyncLimits.clipped($0.name), brand: $0.brandID, enabled: !usage.disabled.contains($0.id),
                      builtIn: $0.isBuiltIn, wsl: false, asOf: asOf[$0.id]?.milliseconds)
            }.filter(\.isValid)
        )
    }
}

extension SyncState.Snapshot {
    init(_ s: ProviderSnapshot) {
        self.init(
            at: s.fetchedAt.milliseconds, plan: s.plan,
            windows: s.windows.map { .init(id: $0.id, label: $0.label, used: $0.usedPercent, resetsAt: $0.resetsAt?.milliseconds, duration: $0.duration,
                                          expiresAt: ($0.expiresAt?.milliseconds).map { min($0, SyncLimits.maxTime) }, measured: $0.measured) },
            resets: s.resetCredits.map { .init(label: $0.label, count: $0.count, expiresAt: $0.expiresAt?.milliseconds, refills: $0.refills) },
            resetsAt: s.resetsReadAt?.milliseconds,
            balances: s.balances.map { .init(label: $0.label, value: $0.value, detail: $0.detail) },
            notes: s.notes.filter(\.params.isEmpty) // 有参数的可能带着系统或厂商的原文
        )
    }

    /// 还原成本机的类型。余额的数值不在里面，历史另外同步。
    var local: ProviderSnapshot {
        func date(_ time: Int64?) -> Date? { time.map { Date(milliseconds: Int($0)) } }
        return ProviderSnapshot(
            plan: plan,
            windows: windows.map {
                QuotaWindow(id: $0.id, label: $0.label.isKnown ? $0.label : WindowNaming.label(forDuration: $0.duration), usedPercent: $0.used, resetsAt: date($0.resetsAt), duration: $0.duration,
                            expiresAt: date($0.expiresAt), measured: $0.measured)
            },
            resetCredits: resets.map { ResetCredit(label: $0.label.orUnknown, count: $0.count, expiresAt: date($0.expiresAt), refills: $0.refills?.orUnknown) },
            balances: balances.map { Balance(label: $0.label.orUnknown, value: $0.value.orUnknown, detail: $0.detail?.orUnknown) },
            notes: notes.map(\.orUnknown), fetchedAt: date(at)!, resetsReadAt: date(resetsAt)
        )
    }
}

extension LocalizedMessage {
    /// 对方版本较新时，可能发来这一版没有的词条。
    var isKnown: Bool {
        Catalog.bundled.contains(key) && params.values.allSatisfy { if case let .message(message) = $0 { message.isKnown } else { true } }
    }
    var orUnknown: LocalizedMessage { isKnown ? self : LocalizedMessage("sync.unknownText") }
}
