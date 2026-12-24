import Foundation

/// Codex：`token_usage_record` 每次请求一条。目录不在记录里，模型也常常不在，要按 `turn_id` 找 `turn_context`。
enum CodexLogReader {
    /// 续读时需要恢复的上下文。
    private struct State: Codable {
        struct Turn: Codable {
            var model: String?
            var cwd: String?
        }

        /// 最近一次写明的，本轮的 `turn_context` 还没到时先用它。
        var latest = Turn()
        /// 见过的每一轮。几轮可能交错着写，不能只留最近的。
        var turns: [String: Turn] = [:]
        var serviceTier: String?
    }

    private struct Kind: Decodable {
        struct Payload: Decodable { let type: String? }
        let type: String
        let payload: Payload
    }

    private struct Meta: Decodable {
        struct Payload: Decodable { let cwd: String? }
        let payload: Payload
    }

    private struct TurnContext: Decodable {
        struct Payload: Decodable {
            let turn_id: String
            let model: String
            let cwd: String?
        }
        let payload: Payload
    }

    private struct Settings: Decodable {
        struct Payload: Decodable {
            struct Values: Decodable { let service_tier: String? }
            let thread_settings: Values
        }
        let payload: Payload
    }

    private struct Record: Decodable {
        struct Payload: Decodable {
            struct Usage: Decodable {
                let input_tokens: Int
                let output_tokens: Int
                let cached_input_tokens: Int?
                let cache_write_input_tokens: Int?
                let reasoning_output_tokens: Int?
            }
            let response_id: String
            let session_id: String
            let turn_id: String
            let model: String?
            let usage: Usage
        }
        let timestamp: String
        let payload: Payload
    }

    /// 从头到某一行为止的读取结果。
    private struct Parser {
        /// 用量先于这一轮的 `turn_context` 出现时，下轮要退回到的位置。
        struct Checkpoint {
            let offset: Int64
            let state: State
            let badLines: Int
            let turnID: String
        }

        var state: State
        var badLines: Int
        var events: [UsageEvent] = []
        var waiting: [(checkpoint: Checkpoint, eventIndex: Int, needsModel: Bool)] = []
        let decoder = JSONDecoder()

        mutating func line(_ line: UnsafeRawBufferPointer, at offset: Int64) {
            // 类型写在行首；正文里的同名文字带转义符，不会匹配。
            guard line.contains("\"token_usage_record\"", within: 400) || line.contains("\"turn_context\"", within: 400)
                || line.contains("\"thread_settings_applied\"", within: 400) || line.contains("\"session_meta\"", within: 400)
            else { return }
            do { try parse(line.data, at: offset) } catch { badLines += 1 }
        }

        private mutating func parse(_ data: Data, at offset: Int64) throws {
            let kind = try decoder.decode(Kind.self, from: data)
            switch (kind.type, kind.payload.type) {
            case ("session_meta", _):
                state.latest.cwd = try decoder.decode(Meta.self, from: data).payload.cwd
            case ("turn_context", _):
                let turn = try decoder.decode(TurnContext.self, from: data).payload
                state.latest = State.Turn(model: turn.model, cwd: turn.cwd ?? state.latest.cwd)
                state.turns[turn.turn_id] = state.latest
                for item in waiting where item.checkpoint.turnID == turn.turn_id {
                    events[item.eventIndex].project = state.latest.cwd
                    if item.needsModel { events[item.eventIndex].model = turn.model }
                }
                waiting.removeAll { $0.checkpoint.turnID == turn.turn_id }
            case ("event_msg", "thread_settings_applied"):
                state.serviceTier = try decoder.decode(Settings.self, from: data).payload.thread_settings.service_tier
            case ("token_usage_record", _):
                let record = try decoder.decode(Record.self, from: data)
                let p = record.payload
                let cached = p.usage.cached_input_tokens ?? 0
                let written = p.usage.cache_write_input_tokens ?? 0
                let known = state.turns[p.turn_id], turn = known ?? state.latest
                let event = UsageEvent(
                    id: p.response_id, ts: try UsageTime.milliseconds(record.timestamp),
                    sessionID: p.session_id, project: turn.cwd, model: p.model ?? turn.model, serviceTier: state.serviceTier,
                    // 日志里的 input 包含缓存读写，output 包含推理。
                    input: p.usage.input_tokens - cached - written, output: p.usage.output_tokens,
                    reasoning: p.usage.reasoning_output_tokens,
                    cacheRead: cached, cacheWrite5m: written, cacheWrite1h: 0
                )
                guard !event.isEmpty else { return }
                if known == nil {
                    waiting.append((Checkpoint(offset: offset, state: state, badLines: badLines, turnID: p.turn_id), events.count, p.model == nil))
                }
                events.append(event)
            default:
                break
            }
        }
    }

    static func read(_ log: UsageLog, previous: LogProgress?) throws -> LogReadResult {
        let version = log.source.parserVersion
        let file = try JSONLReader.OpenFile(path: log.path)
        var progress = LogProgress(path: log.path, signature: file.signature, parserVersion: version)

        if log.path.hasSuffix(".zst") {
            var parser = Parser(state: State(), badLines: 0)
            var splitter = LineSplitter(start: 0)
            try JSONLReader.readZstd(file) { chunk in splitter.feed(chunk) { parser.line($0, at: $1) } }
            progress.badLines = parser.badLines
            return LogReadResult(replacesAll: true, events: parser.events, progress: progress)
        }

        let resume = try previous.flatMap { try JSONLReader.canResume(file, path: log.path, from: $0, version: version) ? $0 : nil }
        let state = try resume?.resumeState.map { try JSONDecoder().decode(State.self, from: Data($0.utf8)) }
        var parser = Parser(state: state ?? State(), badLines: resume?.badLines ?? 0)
        var splitter = LineSplitter(start: resume?.offset ?? 0)
        try file.read(from: splitter.consumed) { chunk in splitter.feed(chunk) { parser.line($0, at: $1) } }

        // 还在等 `turn_context` 的用量先记在上一轮的目录和模型名下，下轮从第一条这样的记录重读更正。
        let first = parser.waiting.first?.checkpoint
        progress.offset = first?.offset ?? splitter.consumed
        progress.badLines = first?.badLines ?? parser.badLines
        progress.resumeState = String(decoding: try JSONEncoder().encode(first?.state ?? parser.state), as: UTF8.self)
        progress.tailHash = try file.tailHash(before: progress.offset)
        return LogReadResult(replacesAll: resume == nil, events: parser.events, progress: progress)
    }
}
