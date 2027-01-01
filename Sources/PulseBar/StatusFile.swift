import Foundation

/// 给状态栏脚本读的 `status.json`，字段的定义见 docs/status-file.md，两端相同。
/// 只有这里列出的内容会写进文件：来源写产品名，不写用户起的名字；错误只写种类，原文里可能有路径。没有值的字段不写。
struct StatusFile: Encodable, Equatable {
    struct Source: Encodable, Equatable {
        let id: UUID
        let provider: String
        let name: String
        /// 本项的读数和错误来自哪台电脑。`localCredits` 另写自己的。
        let machine: Machine
        /// 这些额度是什么时候读到的；从没读到过时没有。
        let readAt: Int?
        let error: SyncState.Failure?
        let windows: [Window]
        let partial: Bool
        let partialReason: PartialReason?
        let lastKnown: Bool?
        let balances: [QuotaBalance]?
        /// 仅在切换整条读数会丢掉有效窗口时填写。旧 CLI 不认识它，也不会借用窗口时间。
        let localCredits: LocalCredits?
    }

    struct Machine: Encodable, Equatable {
        /// 匿名标识，见 `SyncID.machine`。
        let id: String
        let local: Bool
        /// 用户专门为脚本起的别名，没起就没有。不用设备名代替。
        var alias: String?

        static let maxAlias = 32

        /// 一行以内、最多 32 个 Unicode 标量。控制和格式字符、换行换成空格。什么都不剩时为 nil。
        static func alias(_ input: String) -> String? {
            let line = input.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            let alias = String(String.UnicodeScalarView(line.unicodeScalars.prefix(maxAlias))).trimmingCharacters(in: .whitespaces)
            return alias.isEmpty ? nil : alias
        }
    }

    struct LocalCredits: Encodable, Equatable {
        let machine: Machine
        let readAt: Int
        let value: Decimal
    }

    enum PartialReason: String, Encodable {
        case resetCredits = "reset_credits", resetExpiry = "reset_expiry", amountScope = "amount_scope", remoteAmounts = "remote_amounts"
        case included, amount, display, note
    }

    struct Window: Encodable, Equatable {
        let id: String
        let name: String
        let remaining: Int
        let resetsAt: Int?
        let expiresAt: Int?
        let period: String?
        let measured: Bool?
    }

    struct Today: Encodable, Equatable {
        let date: String
        let tokens: Int
        let readAt: Int
    }

    var version = 1
    /// 每条记录的 error 都对应实际读数的来源。旧版合卡时可能用了另一成员的错误。
    let resultScoped = true
    /// 时间都是 UTC 秒。
    let writtenAt: Int
    let sources: [Source]
    let today: Today?

    /// `usageReadAt`：用量统计到什么时候；这次启动还没读完一轮时为 nil，不写今日用量。
    /// `me`：本机的设备 ID。`aliases`：设备 ID → 别名。
    @MainActor init(me: String, aliases: [String: String] = [:], entries: [QuotaStore.Entry], usage: UsageSummary, usageReadAt: Date?, calendar: Calendar, now: Date, includeBalances: Bool) {
        writtenAt = now.seconds
        let localMachine = Machine(id: SyncID.machine(device: me, os: "macos"), local: true, alias: aliases[me])
        sources = entries.map { entry in
            let provider = entry.descriptor.id
            let local = Self.localAmounts(for: entry, at: now)
            let amounts = local?.amounts ?? entry.state.snapshot.map { Self.amounts($0, provider: provider) } ?? []
            let balances = includeBalances ? amounts.filter(\.exportable) : []
            var localSnapshot: ProviderSnapshot?
            var localCredits: LocalCredits?
            if includeBalances, let local {
                // 优先整条切换，时间、窗口和备注一起走。只有 Codex 可能另有本机缺少的窗口。
                let covered = entry.historyWindows.filter { !$0.isOver(at: now) }.allSatisfy { window in
                    local.snapshot.windows.contains { $0.id == window.id && Self.period($0) == Self.period(window) && !$0.isOver(at: now) }
                }
                if provider == "codex", !covered {
                    localCredits = LocalCredits(machine: localMachine, readAt: local.snapshot.fetchedAt.seconds, value: local.amounts[0].value)
                } else {
                    localSnapshot = local.snapshot
                }
            }
            let snapshot = localSnapshot ?? entry.state.snapshot
            let remote = localSnapshot == nil ? entry.merged.map(\.readingDevice).flatMap { $0.isLocal ? nil : $0 } : nil
            let reason = Self.partialReason(snapshot, provider: provider, remote: entry.merged?.resultDevice != nil && local == nil,
                                            amounts: amounts, balances: balances, includeBalances: includeBalances)
            // Qoder 的到期日是套餐的有效期，不作为周期重置或改变历史记录。
            let planEnd = entry.descriptor.id == "qoder" ? amounts.first { $0.kind == .included }?.expiresAt : nil
            return Source(
                id: entry.id, provider: entry.descriptor.id, name: entry.descriptor.name,
                machine: remote.map { Machine(id: SyncID.machine(device: $0.id, os: $0.os), local: false, alias: aliases[$0.id]) } ?? localMachine, readAt: snapshot?.fetchedAt.seconds,
                error: entry.readingFailure,
                windows: (localSnapshot?.windows ?? entry.historyWindows).map {
                    Window(id: $0.id, name: $0.label.short.text, remaining: Int($0.remainingPercent.rounded()),
                           resetsAt: $0.resetsAt?.seconds, expiresAt: ($0.expiresAt ?? ($0.id == "plan" ? planEnd : nil))?.seconds,
                           period: Self.period($0), measured: $0.measured)
                }, partial: reason != nil, partialReason: entry.readingFailure == nil ? reason : nil,
                lastKnown: localSnapshot == nil && entry.staleAt != nil ? true : nil,
                balances: balances.isEmpty || localCredits != nil ? nil : balances, localCredits: localCredits
            )
        }
        today = usageReadAt.flatMap { readAt in
            usage.days.last.map {
                Today(date: $0.formatted(Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day()), tokens: usage.totals(last: 1).tokens, readAt: readAt.seconds)
            }
        }
    }

    private static func unlimited(_ snapshot: ProviderSnapshot?, provider: String) -> Bool {
        provider == "codex" && snapshot?.balances.count == 1 && snapshot?.balances.first?.value.key == "provider.codex.creditsUnlimited"
    }

    /// 合卡时已经核对提供者、账号和本机失败状态。同步不含数值，不能把远端失败改写成成功。
    private static func localAmounts(for entry: QuotaStore.Entry, at now: Date) -> (snapshot: ProviderSnapshot, amounts: [QuotaBalance])? {
        let provider = entry.descriptor.id
        guard let local = entry.merged?.localReading, entry.readingFailure == nil,
              !unlimited(entry.state.snapshot, provider: provider),
              (0...Int(QuotaStore.Entry.longestAge)).contains(now.seconds - local.fetchedAt.seconds) else { return nil }
        let amounts = amounts(local, provider: provider)
        if provider == "codex" {
            guard amounts.count == 1, let credit = amounts.first, credit.kind == .total, credit.unit == "credits",
                  credit.value.isFinite, credit.resetsAt == nil, credit.expiresAt == nil else { return nil }
        } else {
            guard amounts.contains(where: \.exportable), amounts.allSatisfy({ $0.resetsAt == nil && $0.expiresAt == nil }) else { return nil }
        }
        return (local, amounts)
    }

    /// 只解释获选读数。导出一个可核实的原因，不带备注参数、金额或设备信息。
    private static func partialReason(_ reading: ProviderSnapshot?, provider: String, remote: Bool, amounts: [QuotaBalance], balances: [QuotaBalance],
                                      includeBalances: Bool) -> PartialReason? {
        guard let snapshot = reading else { return nil }
        // 同步保留窗口和 Claude 的重置卡查询失败标志，不传数值余额。
        // Codex 明确不限额时没有应导出的积分数值。只认来源生成的固定词条。
        let unlimited = unlimited(snapshot, provider: provider)
        let windowsOnly = ["claude", "antigravity", "minimax"].contains(provider) || unlimited
        if !includeBalances && !amounts.isEmpty { return .amountScope }
        if remote && !windowsOnly { return .remoteAmounts }
        // 旧版月套餐只存了另购余额。不能从百分比或显示文本倒推套餐金额。
        if provider == "ollama", snapshot.windows.contains(where: { $0.id == "monthly" }),
           !balances.contains(where: { $0.kind == .included }) { return .included }
        if amounts.count != balances.count { return .amount }
        for note in snapshot.notes {
            switch note.key {
            case "provider.claude.resetsIneligible" where provider == "claude": continue
            case "provider.claude.resetsPending", "provider.claude.resetsRejected", "provider.claude.resetsMissing",
                 "provider.credit.unreadable": return .resetCredits
            case "provider.credit.expiryUnreadable": return .resetExpiry
            default: return .note
            }
        }
        // Claude Extra usage 是累计消费，不是应导出的剩余金额。
        if balances.isEmpty, !unlimited, snapshot.balances.contains(where: { provider != "claude" || $0.label.key != "provider.claude.extraUsage" }) {
            return .display
        }
        return nil
    }

    private static func amounts(_ snapshot: ProviderSnapshot, provider: String) -> [QuotaBalance] {
        if let balances = snapshot.quotaBalances { return balances }
        // 旧缓存里这两家只有花费统计，可能含冻结金额或用 0 补过缺值。
        if provider == "mimo" || provider == "commandcode" { return [] }
        return (snapshot.balanceAmounts ?? []).map { amount in
            let kind: QuotaBalance.Kind = switch amount.kind {
            case .toppedUp: .toppedUp
            case .granted: .granted
            case .total: .total
            }
            return QuotaBalance(kind: kind, unit: amount.currency, value: amount.value)
        }
    }

    /// 主窗口也可能是一周。只写产品已识别的周期，不把标题或模型名当周期。
    private static func period(_ window: QuotaWindow) -> String? {
        switch window.label.key.split(separator: ".").last {
        case "fiveHour": return "5h"
        case "weekly": return "week"
        case "monthly", "monthlyTotal", "monthlySpend": return "month"
        case "daily": return "day"
        case "hours":
            guard let duration = window.duration, let hours = Int(exactly: (duration / 3600).rounded()),
                  (1...23).contains(hours) else { return nil }
            return "\(hours)h"
        case "plan": return "plan"
        default: return nil
        }
    }

    /// 临时文件从创建起就只有所有者能读写。原子替换也收紧旧文件权限。
    @discardableResult
    func write(to url: URL) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var single = encoder.singleValueContainer()
            try single.encode(date.seconds)
        }
        let data = try encoder.encode(self)
        let temp = url.deletingLastPathComponent().appending(path: ".status-\(UUID().uuidString)")
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { unlink(temp.path) }
        try handle.write(contentsOf: data)
        try handle.close()
        var info = stat()
        guard lstat(temp.path, &info) == 0, rename(temp.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return Self.identity(info)
    }

    /// 仅认领最后一次原子写出的那份文件。重启后不用读内容，也不跟随链接或递归删除目录。
    private static func identity(_ info: stat) -> String {
        let born = info.st_birthtimespec, modified = info.st_mtimespec
        return "\(info.st_dev):\(info.st_ino):\(born.tv_sec):\(born.tv_nsec):\(modified.tv_sec):\(modified.tv_nsec):\(info.st_size)"
    }

    /// 文件已清除或本来就不在时返回 true。没有写入记录或文件被替换时只提示用户。
    static func revoke(at url: URL, matching identity: String?) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return true }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard let identity, info.st_mode & S_IFMT == S_IFREG, Self.identity(info) == identity else { return false }
        if unlink(url.path) != 0 && errno != ENOENT { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return true
    }
}

private extension QuotaBalance {
    var exportable: Bool { ["CNY", "USD", "EUR", "credits"].contains(unit) && value.isFinite }
}

private extension Date {
    var seconds: Int { Int(timeIntervalSince1970) }
}
