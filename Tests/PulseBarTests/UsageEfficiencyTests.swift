import Foundation
import Testing
@testable import PulseBar

/// 缓存命中率和输出速度：只用日志里真实的生成耗时，没有就是没有。口径见 docs/local-usage.md 第十九节。
struct UsageEfficiencyTests {
    /// OpenCode 2：从第一个 token 到收完。
    @Test(arguments: [
        ("正常", #""firstToken":1000,"streamed":3000"#, 80, 20, "推理推理推理推理推理推理推理推理推理推理推理", 2000),
        ("没有推理", #""firstToken":1000,"streamed":3000"#, 100, 0, "", 2000),
        ("推理没有发回来：第一个 token 之前就生成了", #""firstToken":1000,"streamed":3000"#, 80, 20, "摘要", nil),
        ("攒好了一次发过来", #""firstToken":1000,"streamed":1010"#, 100, 0, "", nil),
        ("时钟回拨", #""firstToken":3000,"streamed":1000"#, 100, 0, "", nil),
        ("旧版没有第一个 token 的时间：不拿整个请求的时长代替", #""streamed":3000"#, 100, 0, "", nil),
    ] as [(String, String, Int, Int, String, Int?)])
    func openCodeGenerationTime(_ note: String, times: String, output: Int, reasoning: Int, text: String, expected: Int?) async throws {
        let box = try UsageTests.Sandbox(), code = try UsageTests.OpenCode(box)
        try code.session("one")
        let data = #"{"time":{"created":0,"completed":9000,\#(times)},"model":{"id":"glm-5.4","providerID":"zai"},"content":[{"type":"reasoning","text":"\#(text)"},{"type":"text","text":"答案"}],"tokens":{"input":10,"output":\#(output),"reasoning":\#(reasoning),"cache":{"read":0,"write":0}}}"#
        try code.db!.execute("INSERT INTO session_message VALUES ('m', 'one', 'assistant', 1, 1797760800000, 1797760800000, '\(data)')")
        try await box.scan()
        let event = try #require(box.events().values.first)
        #expect(event.output == 100 && event.generationMs == expected, "\(note)")
    }

    /// Kimi Code 2.6 到 2.9 的 `step.end` 没有型号，但有耗时。
    @Test func kimiGenerationTime() async throws {
        let box = try UsageTests.Sandbox()
        let usage = #"{"inputOther":10,"output":50,"inputCacheRead":300,"inputCacheCreation":20}"#
        try box.write(".kimi-code/sessions/w/session_1/agents/main/wire.jsonl",
            #"{"type":"usage.record","model":"k3","usage":\#(usage),"usageScope":"turn","time":1797760800000}"# + "\n"
                + #"{"type":"context.append_loop_event","event":{"type":"step.end","uuid":"s","turnId":"0","step":1,"usage":\#(usage),"llmFirstTokenLatencyMs":900,"llmStreamDurationMs":1250},"time":1797760801000}"# + "\n")
        try await box.scan()
        let events = try box.events().values
        #expect(events.map(\.generationMs) == [1250] && events.map(\.model) == ["k3"])
    }

    /// Copilot：整次调用减去第一个输出之前的部分。有推理时看不出它发没发回来，不算。
    @Test(arguments: [(0, 900.0 as Double?, 600 as Int?), (20, 900, nil), (0, nil, nil)]) func copilotGenerationTime(reasoning: Int, first: Double?, expected: Int?) async throws {
        let box = try UsageTests.Sandbox(), timing = #""duration":1500,"# + (first.map { #""outputTtftMs":\#($0),"# } ?? "")
        try box.write(UsageTests.copilotLog, UsageTests.copilot(1).replacing(#""reasoningTokens":20,"#, with: #""reasoningTokens":\#(reasoning),"# + timing))
        try await box.scan()
        #expect(try box.events().values.map(\.generationMs) == [expected])
    }

    /// 合计后再相除：慢的长回答不能被快的短回答拉高。没有耗时的不进分子也不进分母，覆盖率另写。
    @Test func speedIsWeightedAndMissingTimesAreLeftOut() {
        var pricer = UsagePricer(), totals = UsageTotals()
        for (output, time) in [(1000, 20_000), (10, 10), (5000, nil)] as [(Int, Int?)] {
            totals += pricer.totals(of: UsageEvent(id: "\(output)", ts: 0, sessionID: "", model: "m", input: 0, output: output, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0, generationMs: time))
        }
        #expect(totals.timedOutput == 1010 && totals.outputSpeed.map { ($0 * 100).rounded() } == 5047)
        #expect(UsageTotals(output: 5000).outputSpeed == nil)
    }

    @Test func hitRateNeedsCacheActivity() {
        #expect(UsageTotals(input: 100, output: 900, cacheRead: 300, cacheWrite: 100).cacheHitRate == 0.6) // 输出不在分母里
        #expect(UsageTotals(input: 100).cacheHitRate == nil)
        #expect(UsageTotals(input: 100, cacheWrite: 100).cacheHitRate == 0) // 写了没读到，是真的 0
        #expect([0.0, 0.0004, 0.6, 0.29, 0.9996, 1].map(MetricFormat.hitRate) == ["0.0%", "<0.1%", "60.0%", "29.0%", "99.9%", "100.0%"])
    }
}
