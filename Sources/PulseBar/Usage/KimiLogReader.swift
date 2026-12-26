import Foundation

/// Kimi Code：`~/.kimi-code/sessions/<工作区>/<会话>/agents/<代理>/wire.jsonl`，每次请求一条 `usage.record`。
/// 官方源码里 `usageScope` 只说明请求属于哪一类（一轮对话、压缩上下文、预测下一句），三种都是单次用量，不是累计。
enum KimiLogReader {
    private struct State: Codable {
        /// 用量记录写的是用户配置里的名字，真正的型号在请求记录里。
        var models: [String: String] = [:]
    }

    private struct Kind: Decodable { let type: String }

    private struct Request: Decodable {
        let model: String
        let modelAlias: String?
    }

    private struct Record: Decodable {
        struct Usage: Decodable {
            let inputOther: Int
            let output: Int
            let inputCacheRead: Int?
            let inputCacheCreation: Int
        }

        let model: String
        let usage: Usage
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
        return try JSONLReader.read(log, previous: previous, state: State()) { line, state in
            switch try decoder.decode(Kind.self, from: line).type {
            case "llm.request":
                let request = try decoder.decode(Request.self, from: line)
                if let alias = request.modelAlias { state.models[alias] = request.model }
            case "usage.record":
                let record = try decoder.decode(Record.self, from: line), usage = record.usage, read = usage.inputCacheRead ?? 0
                return UsageEvent(
                    id: requestID(time: record.time, input: usage.inputOther, output: usage.output, cacheRead: read, cacheWrite: usage.inputCacheCreation),
                    ts: record.time, sessionID: session.lastPathComponent, project: project,
                    // 登录后自带的型号都以 kimi-code/ 开头。
                    model: state.models[record.model] ?? record.model.replacing(#/^kimi-code\//#, with: ""), serviceTier: nil,
                    input: usage.inputOther, output: usage.output, reasoning: nil,
                    cacheRead: read, cacheWrite5m: usage.inputCacheCreation, cacheWrite1h: 0
                )
            default:
                break
            }
            return nil
        } where: { $0.contains("\"usage.record\"") || $0.contains("\"llm.request\"") }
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
