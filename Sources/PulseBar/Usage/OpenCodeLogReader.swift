import Foundation

/// OpenCode：所有会话在一个库里，`~/.local/share/opencode/opencode.db`。新版的消息在 `session_message`，1.x 的在 `message`。
/// 只读用量、模型、供应商、时间和目录，不取对话内容。每轮只读上次之后改过的行，结果只增不减：
/// 用户删掉会话、回退几轮之后，行就没有了，花掉的用量还在。格式和依据见 docs/local-usage.md 第十七节。
enum OpenCodeLogReader {
    private struct State: Codable {
        /// 读到过的最大 `time_updated`。
        var updated: Int64 = 0
    }

    private struct Record: Decodable {
        struct Tokens: Decodable {
            struct Cache: Decodable { let read, write: Double }
            let input, output, reasoning: Double
            let cache: Cache
            /// 厂商给的总数，只有 2026 年 2 月以后的 1.x 有。
            let total: Double?
        }

        let tokens: Tokens?
        let model, provider: String?
        /// 收到第一个 token 到收完的毫秒数，2.x 才有。
        let generation: Double?
    }

    /// v1.3.16 起 `output` 不含推理（官方提交 280eb16e77）。这是它的发布时间，2026-04-06T03:45:09Z。
    private static let reasoningSplitOut: Int64 = 1_775_447_109_000

    static func read(_ log: UsageLog, previous: LogProgress?) throws -> LogReadResult {
        let version = log.source.parserVersion
        let resume = previous.flatMap { $0.parserVersion == version ? $0 : nil }
        let last = try resume?.resumeState.map { try JSONDecoder().decode(State.self, from: Data($0.utf8)) } ?? State()
        var state = last, badRows = resume?.badLines ?? 0
        var events: [UsageEvent] = []
        try SQLiteConnection.readForeign(log.path) { db in
            for query in try queries(db, worktrees: log.source.root + "/worktree/") {
                try db.query(query, [.int(last.updated)]) { row in
                    let updated = Int64(row.int(0))
                    state.updated = max(state.updated, updated)
                    do {
                        guard let json = row.string(4) else { throw UsageError.malformed(.verbatim("JSON")) }
                        let record = try JSONDecoder().decode(Record.self, from: Data(json.utf8))
                        if let event = event(record, ts: Int64(row.int(1)), sessionID: row.string(2)!, project: row.string(3)), !event.isEmpty { events.append(event) }
                    } catch {
                        // 水位上的那几行每轮都会再读到，只数一次。
                        if updated > last.updated { badRows += 1 }
                    }
                }
            }
        }
        return LogReadResult(
            replacesAll: false, events: events,
            progress: LogProgress(
                path: log.path, signature: log.signature,
                resumeState: String(decoding: try JSONEncoder().encode(state), as: UTF8.self), badLines: badRows, parserVersion: version
            )
        )
    }

    /// 列依次是：修改时间、创建时间、会话、目录、用量。JSON 坏了的行，用量为空。
    private static func queries(_ db: SQLiteConnection, worktrees: String) throws -> [String] {
        var tables: Set<String> = []
        try db.query("SELECT name FROM sqlite_master WHERE type = 'table'") { tables.insert($0.string(0)!) }
        // OpenCode 自己建的工作树都在它的数据目录里，算进所属的项目。
        let prefix = "'" + worktrees.replacing("'", with: "''") + "'"
        let directory = "CASE WHEN substr(s.directory, 1, length(\(prefix))) = \(prefix) THEN coalesce((SELECT worktree FROM project p WHERE p.id = s.project_id), s.directory) ELSE s.directory END"
        // 推理没有发回来，或者只发了摘要时，推理 token 是在第一个 token 之前生成的，不能除以后面那段时间。判断办法和 OpenCode 自己的一样：
        // 发回来的推理文字，每个推理 token 不到一个字符。只在库里数长度，内容不读出来。
        let showsReasoning = """
        coalesce(json_extract(m.data, '$.tokens.reasoning'), 0) <= (
            SELECT total(length(json_extract(p.value, '$.text'))) FROM json_each(m.data, '$.content') p WHERE json_extract(p.value, '$.type') = 'reasoning')
        """
        var queries: [String] = []
        if tables.contains("message") {
            queries.append("""
            SELECT m.time_updated, m.time_created, m.session_id, \(directory), CASE WHEN json_valid(m.data) THEN json_object(
                'tokens', json_extract(m.data, '$.tokens'), 'model', json_extract(m.data, '$.modelID'), 'provider', json_extract(m.data, '$.providerID')) END
            FROM message m LEFT JOIN session s ON s.id = m.session_id
            WHERE m.time_updated >= ? AND (NOT json_valid(m.data) OR json_extract(m.data, '$.role') = 'assistant')
            """)
        }
        if tables.contains("session_v2") {
            // 没写完的不读：重试会沿用同一行，里面可能还是上一次的用量，写完时修改时间会再变。
            // Claude Agent 的对话由 Claude Code 完成，已经记在它自己的日志里；压缩上下文不留那边的日志，照算。
            // 从 1.x 升级上来的消息，编号不变，旧表也还在，以旧表为准：升级时丢了判断推理要用的 `total`。
            queries.append("""
            SELECT m.time_updated, m.time_created, m.session_id, \(directory), CASE WHEN json_valid(m.data) THEN json_object(
                'tokens', json_extract(m.data, '$.tokens'), 'model', json_extract(m.data, '$.model.id'), 'provider', json_extract(m.data, '$.model.providerID'),
                'generation', CASE WHEN \(showsReasoning) THEN json_extract(m.data, '$.time.streamed') - json_extract(m.data, '$.time.firstToken') END) END
            FROM session_message m LEFT JOIN session_v2 s ON s.id = m.session_id
            WHERE m.time_updated >= ? AND m.type IN ('assistant', 'compaction') AND (NOT json_valid(m.data) OR m.type = 'compaction' OR (
                json_extract(m.data, '$.time.completed') IS NOT NULL AND json_extract(m.data, '$.model.providerID') IS NOT 'claude-agent'))
                \(tables.contains("message") ? "AND NOT EXISTS (SELECT 1 FROM message o WHERE o.id = m.id)" : "")
            """)
        }
        return queries
    }

    /// `input` 不含缓存。`output` 现在不含推理，1.3.16 以前含：有总数的按总数判断，没有的按时间。
    private static func event(_ record: Record, ts: Int64, sessionID: String, project: String?) -> UsageEvent? {
        guard let tokens = record.tokens else { return nil } // 没有发出去，或者失败了
        // 官方读的时候也把负数当 0：1.x 有过缓存比输入还多的记录。
        func count(_ value: Double) -> Int { Int(max(0, value)) }
        let input = count(tokens.input), read = count(tokens.cache.read), write = count(tokens.cache.write), reasoning = count(tokens.reasoning)
        let included = tokens.total.map { count($0) < input + count(tokens.output) + reasoning + read + write } ?? (ts < reasoningSplitOut)
        let output = count(tokens.output) + (included ? 0 : reasoning)
        var event = UsageEvent(
            id: requestID(time: ts, input: input, output: output, cacheRead: read, cacheWrite: write),
            ts: ts, sessionID: sessionID, project: project, model: record.model, serviceTier: nil,
            input: input, output: output, reasoning: reasoning, cacheRead: read, cacheWrite5m: write, cacheWrite1h: 0, channel: UsageChannel.code(openCode: record.provider)
        )
        event.setGeneration(record.generation)
        return event
    }

    /// 分叉会把历史抄到新会话，消息换新编号，时间和用量不变。所以时间和用量都相同就是同一次。
    static func requestID(time: Int64, input: Int, output: Int, cacheRead: Int, cacheWrite: Int) -> String {
        "\(time):\(input):\(output):\(cacheRead):\(cacheWrite)"
    }
}
