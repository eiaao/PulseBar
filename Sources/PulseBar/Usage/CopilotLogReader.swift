import Foundation

/// GitHub Copilot CLI：`~/.copilot/session-state/<会话>/events.jsonl`，每次模型调用一条 `session.usage_record`。
/// 只有累计值的旧会话（`session.shutdown` 的 `modelMetrics`）分不出每次请求，不统计。
/// 字段见官方 `@github/copilot-sdk` 的 `AssistantUsageData`、`UsageAccountingIdentity`。
enum CopilotLogReader {
    private struct State: Codable {
        /// 用量记录里没有目录，取最近一次写明的。
        var cwd: String?
    }

    private struct Kind: Decodable { let type: String }

    private struct Place: Decodable { let cwd: String }

    /// `session.start`、`session.resume`。
    private struct Opening: Decodable {
        struct Payload: Decodable { let context: Place? }
        let data: Payload
    }

    /// `session.context_changed`。
    private struct Move: Decodable { let data: Place }

    private struct Record: Decodable {
        struct Payload: Decodable { let usage: Usage }

        struct Usage: Decodable {
            struct Accounting: Decodable {
                let sourceSessionId: String
                let sequence: Int
            }

            let model: String
            let inputTokens: Int?
            let outputTokens: Int?
            let cacheReadTokens: Int?
            let cacheWriteTokens: Int?
            let reasoningTokens: Int?
            let accounting: Accounting?
            /// 整次调用的毫秒数，和其中等第一个输出的部分（文字、推理、工具调用都算输出）；只有流式的才有后一项。
            let duration: Double?
            let outputTtftMs: Double?
        }

        let id: String
        let timestamp: String
        let data: Payload
    }

    static func read(_ log: UsageLog, previous: LogProgress?) throws -> LogReadResult {
        let decoder = JSONDecoder()
        return try JSONLReader.read(log, previous: previous, state: State()) { line, state in
            switch try decoder.decode(Kind.self, from: line).type {
            case "session.start", "session.resume":
                if let place = try decoder.decode(Opening.self, from: line).data.context { state.cwd = place.cwd }
            case "session.context_changed":
                state.cwd = try decoder.decode(Move.self, from: line).data.cwd
            case "session.usage_record":
                return try event(decoder.decode(Record.self, from: line), log: log, project: state.cwd)
            default:
                break
            }
            return nil
        } where: { $0.contains("\"session.") }
    }

    private static func event(_ record: Record, log: UsageLog, project: String?) throws -> UsageEvent {
        let usage = record.data.usage
        let read = usage.cacheReadTokens ?? 0, written = usage.cacheWriteTokens ?? 0
        var event = UsageEvent(
            id: usage.accounting.map { requestID(session: $0.sourceSessionId, sequence: $0.sequence) } ?? record.id,
            ts: try UsageTime.milliseconds(record.timestamp), sessionID: log.id, project: project, model: usage.model, serviceTier: nil,
            // 日志里的 input 包含缓存读写，output 包含推理。
            input: (usage.inputTokens ?? 0) - read - written, output: usage.outputTokens ?? 0, reasoning: usage.reasoningTokens,
            cacheRead: read, cacheWrite5m: written, cacheWrite1h: 0
        )
        // 有推理时看不出它发没发回来；没发回来的话，是在第一个输出之前生成的。
        if usage.reasoningTokens ?? 0 == 0, let duration = usage.duration, let first = usage.outputTtftMs { event.setGeneration(duration - first) }
        return event
    }

    /// 官方用“哪个会话、第几条”标识一次调用，抄到别的会话里也不变。请求 ID 会同步给别的电脑，而会话 ID 不许外传，所以取哈希。
    static func requestID(session: String, sequence: Int) -> String {
        String(SyncID.hash("pulsebar-copilot-v1", session, String(sequence)).prefix(32))
    }
}
