import Foundation

/// 找出变化的日志，读取并写进 `UsageStore`。由 `AppState.refreshUsage` 保证同一时间只跑一轮。
actor UsageScanner {
    struct Progress: Equatable, Sendable {
        let done: Int
        let total: Int
    }

    private let store: UsageStore

    init(databaseURL: URL = UsageStore.defaultURL) throws {
        store = try UsageStore(url: databaseURL)
    }

    func delete(sourceID: String) throws { try store.delete(sourceID: sourceID) }

    private struct Job: Sendable {
        let log: UsageLog
        let previous: LogProgress?
    }

    /// `rereadAll`：手动“重新扫描”，忽略进度，全部整份重读。
    /// 返回列不出目录的来源和原因；它们不影响其他来源。
    func scan(
        _ sources: [UsageSource], rereadAll: Bool = false, onProgress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws -> [String: LocalizedMessage] {
        var jobs: [Job] = []
        var unreadable: [String: LocalizedMessage] = [:]
        for source in sources {
            // 用户指定的目录没了，多半是盘没挂上或搬走了，不能当成统计完整。内置来源没有目录只是没装。
            if !source.isBuiltIn, !FileManager.default.fileExists(atPath: source.root + "/projects") {
                unreadable[source.id] = LocalizedMessage("usageSources.directoryMissing")
                continue
            }
            let logs: [UsageLog]
            do {
                logs = try Self.logs(of: source)
            } catch {
                unreadable[source.id] = LocalizedMessage(error)
                continue
            }
            let states = try store.logStates(source)
            for log in logs {
                let state = states[log.id]
                if !rereadAll, let state, !state.failed, state.progress.parserVersion == source.parserVersion,
                   state.progress.path == log.path, state.progress.signature == log.signature { continue }
                jobs.append(Job(log: log, previous: rereadAll ? nil : state?.progress))
            }
        }
        // 从最近的日志开始，首次建库时先看到今天和本周的数字。
        jobs.sort { $0.log.signature.mtime > $1.log.signature.mtime }

        let total = jobs.count
        var done = 0
        var pending = jobs.makeIterator()
        try await withThrowingTaskGroup(of: (UsageLog, Result<LogReadResult, Error>).self) { group in
            func startNext() {
                guard let job = pending.next() else { return }
                group.addTask(priority: .utility) { (job.log, Result { try Self.read(job) }) }
            }
            for _ in 0..<4 { startNext() }
            while let (log, result) = try await group.next() {
                switch result {
                case let .success(value): try store.commit(value, for: log)
                case let .failure(error): try store.recordFailure(LocalizedMessage(error), for: log)
                }
                done += 1
                onProgress(Progress(done: done, total: total))
                startNext()
            }
        }
        return unreadable
    }

    private static func read(_ job: Job) throws -> LogReadResult {
        switch job.log.source.kind {
        case .claude: return try ClaudeLogReader.read(job.log, previous: job.previous)
        case .codex: return try CodexLogReader.read(job.log, previous: job.previous)
        case .agy: return try AgyLogReader.read(job.log)
        case .copilot: return try CopilotLogReader.read(job.log, previous: job.previous)
        case .kimi: return try KimiLogReader.read(job.log, previous: job.previous)
        case .opencode: return try OpenCodeLogReader.read(job.log, previous: job.previous)
        }
    }

    // MARK: - 列出日志

    static func logs(of source: UsageSource) throws -> [UsageLog] {
        switch source.kind {
        case .claude:
            let root = source.root + "/projects"
            return try files(under: root, suffixes: [".jsonl"]).map { path, signature in
                UsageLog(source: source, id: String(path.dropFirst(root.count + 1)), path: path, signature: signature)
            }
        case .codex:
            // 压缩和归档只改后缀和目录，文件名不变。压缩途中两份可能同时存在，以 .jsonl 为准。
            var byID: [String: UsageLog] = [:]
            for folder in ["sessions", "archived_sessions"] {
                for (path, signature) in try files(under: source.root + "/\(folder)", suffixes: [".jsonl", ".jsonl.zst"]) {
                    let compressed = path.hasSuffix(".zst")
                    let id = String((path as NSString).lastPathComponent.dropLast(compressed ? 10 : 6))
                    if compressed, byID[id] != nil { continue }
                    byID[id] = UsageLog(source: source, id: id, path: path, signature: signature)
                }
            }
            return Array(byID.values)
        case .agy:
            return try files(under: source.root + "/conversations", suffixes: [".db"]).map { path, signature in
                UsageLog(source: source, id: String((path as NSString).lastPathComponent.dropLast(3)), path: path, signature: signature)
            }
        case .copilot:
            // 会话目录里还有快照、附件等，只看第二层的 events.jsonl。
            let root = source.root + "/session-state"
            return try files(under: root, suffixes: ["/events.jsonl"], depth: 2).map { path, signature in
                UsageLog(source: source, id: String(path.dropFirst(root.count + 1).dropLast(13)), path: path, signature: signature)
            }
        case .kimi:
            // <工作区>/<会话>/agents/<代理>/wire.jsonl
            let root = source.root + "/sessions"
            return try files(under: root, suffixes: ["/wire.jsonl"], depth: 5).map { path, signature in
                UsageLog(source: source, id: String(path.dropFirst(root.count + 1).dropLast(11)), path: path, signature: signature)
            }
        case .opencode:
            // 所有会话都在一个库里。开着的时候，新内容先写进 -wal，看它有没有变。
            let path = source.root + "/opencode.db"
            guard FileManager.default.fileExists(atPath: path) else { return [] }
            let wal = path + "-wal"
            return [UsageLog(source: source, id: "opencode.db", path: path, signature: try FileSignature(path: FileManager.default.fileExists(atPath: wal) ? wal : path))]
        }
    }

    /// 目录不存在表示没装这个工具，不算错误。目录本身是符号链接时跟进去，里面的链接不跟。`depth`：最多看到第几层。
    private static func files(under root: String, suffixes: [String], depth: Int = .max) throws -> [(String, FileSignature)] {
        guard FileManager.default.fileExists(atPath: root) else { return [] }
        var rootPath = Array(root.utf8CString)
        return try rootPath.withUnsafeMutableBufferPointer { buffer in
            var paths: [UnsafeMutablePointer<CChar>?] = [buffer.baseAddress, nil]
            guard let stream = fts_open(&paths, FTS_PHYSICAL | FTS_COMFOLLOW | FTS_NOCHDIR, nil) else { throw UsageError.posix(.readDirectory(root), errno) }
            defer { fts_close(stream) }
            var found: [(String, FileSignature)] = []
            while let entry = fts_read(stream) {
                switch Int32(entry.pointee.fts_info) {
                case FTS_F:
                    let path = String(cString: entry.pointee.fts_path)
                    if suffixes.contains(where: path.hasSuffix) { found.append((path, FileSignature(entry.pointee.fts_statp.pointee))) }
                case FTS_D where Int(entry.pointee.fts_level) >= depth:
                    fts_set(stream, entry, FTS_SKIP)
                case FTS_DNR, FTS_ERR:
                    throw UsageError.posix(.readDirectory(String(cString: entry.pointee.fts_path)), entry.pointee.fts_errno)
                default: // 含 FTS_NS：列目录期间文件被移走，下轮会在新位置看到
                    continue
                }
            }
            return found
        }
    }
}
