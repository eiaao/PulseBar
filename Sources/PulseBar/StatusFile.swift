import Foundation

/// 给状态栏脚本读的 `status.json`，字段的定义见 docs/status-file.md，两端相同。
/// 只有这里列出的内容会写进文件：来源写产品名，不写用户起的名字；错误只写种类，原文里可能有路径。没有值的字段不写。
struct StatusFile: Encodable, Equatable {
    struct Source: Encodable, Equatable {
        let id: UUID
        let provider: String
        let name: String
        /// 这些额度是什么时候读到的；从没读到过时没有。
        let readAt: Int?
        let error: SyncState.Failure?
        let windows: [Window]
    }

    struct Window: Encodable, Equatable {
        let id: String
        let name: String
        let remaining: Int
        let resetsAt: Int?
    }

    struct Today: Encodable, Equatable {
        let date: String
        let tokens: Int
        let readAt: Int
    }

    var version = 1
    /// 时间都是 UTC 秒。
    let writtenAt: Int
    let sources: [Source]
    let today: Today?

    /// `usageReadAt`：用量统计到什么时候；这次启动还没读完一轮时为 nil，不写今日用量。
    @MainActor init(entries: [QuotaStore.Entry], usage: UsageSummary, usageReadAt: Date?, calendar: Calendar, now: Date) {
        writtenAt = now.seconds
        sources = entries.map { entry in
            let state = entry.state, snapshot = state.snapshot
            return Source(
                id: entry.id, provider: entry.descriptor.id, name: entry.descriptor.name, readAt: snapshot?.fetchedAt.seconds,
                error: state.error == nil ? nil : state.failure ?? .other,
                windows: snapshot?.windows.map {
                    Window(id: $0.id, name: $0.label.short.text, remaining: Int($0.remainingPercent.rounded()), resetsAt: $0.resetsAt?.seconds)
                } ?? []
            )
        }
        today = usageReadAt.flatMap { readAt in
            usage.days.last.map {
                Today(date: $0.formatted(Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day()), tokens: usage.totals(last: 1).tokens, readAt: readAt.seconds)
            }
        }
    }

    /// 先写临时文件再改名，读的一方不会看到写了一半的。
    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

private extension Date {
    var seconds: Int { Int(timeIntervalSince1970) }
}
