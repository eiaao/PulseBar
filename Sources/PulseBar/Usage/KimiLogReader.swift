import Foundation

/// Kimi Code：`~/.kimi-code/sessions/<工作区>/<会话>/agents/<代理>/wire.jsonl`，每次请求一条 `usage.record`。
/// 官方源码里 `usageScope` 只说明请求属于哪一类（一轮对话、压缩上下文、预测下一句），三种都是单次用量，不是累计。
enum KimiLogReader {
    private struct State: Codable {
        /// 用量记录写的是用户配置里的名字（别名）。这里是认出来的型号；别名改指别的型号后，只影响以后的用量。
        var models: [String: String] = [:]
        /// 最近一次对话请求。它的型号写在后面的 `step.end` 里，可能要到下一轮才读到。
        var waiting: Record?
    }

    private struct Kind: Decodable { let type: String }

    /// 旧版在请求之前写一条，2.6 起没有了。
    private struct Request: Decodable {
        let model: String
        let modelAlias: String?
    }

    /// 对话里的一步结束，写着生成耗时；2.10 起还带型号。用量和这次请求的 `usage.record` 完全相同。
    private struct LoopEvent: Decodable {
        struct Event: Decodable {
            let type: String
            let model: String?
            let usage: Record.Usage?
            /// 收到第一段输出到收完的毫秒数。
            let llmStreamDurationMs: Double?
        }

        let event: Event
    }

    private struct Record: Codable {
        struct Usage: Codable, Equatable {
            let inputOther: Int
            let output: Int
            let inputCacheRead: Int?
            let inputCacheCreation: Int
        }

        let model: String
        let usage: Usage
        let usageScope: String?
        let time: Int64
    }

    /// 会话的 `state.json`；旧版写在 `workDir`。
    private struct Session: Decodable {
        let cwd: String?
        let workDir: String?
    }

    static func read(_ log: UsageLog, previous: LogProgress?) throws -> LogReadResult {
        let session = URL(filePath: log.path).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let project = try project(session.appending(path: "state.json"))
        let decoder = JSONDecoder()
        func event(_ record: Record, _ state: State, generation: Double? = nil) -> UsageEvent {
            let usage = record.usage, read = usage.inputCacheRead ?? 0
            var event = UsageEvent(
                id: requestID(time: record.time, input: usage.inputOther, output: usage.output, cacheRead: read, cacheWrite: usage.inputCacheCreation),
                ts: record.time, sessionID: session.lastPathComponent, project: project,
                // 登录后自带的型号都以 kimi-code/ 开头。
                model: state.models[record.model] ?? record.model.replacing(#/^kimi-code\//#, with: ""), serviceTier: nil,
                input: usage.inputOther, output: usage.output, reasoning: nil,
                cacheRead: read, cacheWrite5m: usage.inputCacheCreation, cacheWrite1h: 0
            )
            event.setGeneration(generation)
            return event
        }
        return try JSONLReader.read(log, previous: previous, state: State()) { line, state in
            switch try decoder.decode(Kind.self, from: line).type {
            case "llm.request":
                let request = try decoder.decode(Request.self, from: line)
                if let alias = request.modelAlias { state.models[alias] = request.model }
            case "usage.record":
                let record = try decoder.decode(Record.self, from: line)
                if record.usageScope == "turn" { state.waiting = record }
                return event(record, state)
            case "context.append_loop_event":
                let step = try decoder.decode(LoopEvent.self, from: line).event
                guard step.type == "step.end", let record = state.waiting, step.usage == record.usage else { break }
                if let model = step.model { state.models[record.model] = model }
                state.waiting = nil
                return event(record, state, generation: step.llmStreamDurationMs) // 同一个请求 ID，补上刚才那条的型号和耗时
            default:
                break
            }
            return nil
        } where: { $0.contains("\"usage.record\"") || $0.contains("\"step.end\"") || $0.contains("\"llm.request\"") }
    }

    private static func project(_ url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let session = try JSONDecoder().decode(Session.self, from: Data(contentsOf: url))
        return session.cwd ?? session.workDir
    }

    /// 日志里没有请求编号。分叉会话时记录连同毫秒时间原样抄过去，所以用时间加四项用量认出同一次请求。
    /// 不放会话、代理、模型名：前两样抄过去会变，也不许外传；模型名是用户自己起的。
    static func requestID(time: Int64, input: Int, output: Int, cacheRead: Int, cacheWrite: Int) -> String {
        "\(time):\(input):\(output):\(cacheRead):\(cacheWrite)"
    }
}
