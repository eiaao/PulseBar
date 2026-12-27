import Foundation

/// OpenCode Go：官方用量接口，5 小时、每周、每月三个额度。
/// 文档：https://opencode.ai/docs/console/go/ 的 Usage 一节。
struct OpenCodeGoProvider: QuotaProvider {
    let descriptor = ProviderDescriptor(
        id: "opencodego",
        name: "OpenCode Go",
        brandID: "opencode",
        kind: .subscription,
        category: .codingTool,
        summary: LocalizedMessage("provider.opencodego.summary"),
        access: .apiKey(fieldLabel: .verbatim("OpenCode Go API key"), placeholder: "sk-…",
                        helpURL: URL(string: "https://opencode.ai/docs/console/go/")),
        regions: [],
        options: [],
        toolCandidates: [],
        apiHost: "opencode.ai",
        keywords: ["Zen"]
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        let key = try context.requireKey("OpenCode Go")
        let result = try await HTTP.get(URL(string: "https://opencode.ai/inference/go/v1/usage")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
        ])
        if result.status == 403 { throw try notCovered(result.data) }
        var snapshot = try parse(HTTP.requireOK(result, authHint: LocalizedMessage("provider.keyRejected", ["provider": "OpenCode Go"])), now: Date())
        snapshot.accountKey = context.accountKey(key)
        return snapshot
    }

    struct Response: Decodable {
        struct Meter: Decodable {
            let percent: Double
            let resetsAt: String
        }
        struct Usage: Decodable { let rolling, weekly, monthly: Meter }
        let usage: Usage
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let usage = try QuotaJSON.decode(Response.self, from: data, what: LocalizedMessage("provider.payload.usage", ["provider": "OpenCode Go"])).usage
        func window(_ id: String, _ label: String, _ meter: Response.Meter, _ duration: TimeInterval?) -> QuotaWindow {
            QuotaWindow(id: id, label: LocalizedMessage(label), usedPercent: meter.percent, resetsAt: QuotaDates.iso(meter.resetsAt), duration: duration)
        }
        return ProviderSnapshot(windows: [
            window("5h", "window.fiveHour", usage.rolling, 5 * 3600),
            window("weekly", "window.weekly", usage.weekly, 7 * 86400),
            window("monthly", "window.monthly", usage.monthly, nil),
        ], fetchedAt: now)
    }

    /// 403：key 有效，但 Go 不管它，例如没有订阅。原因在返回的文字里。
    func notCovered(_ data: Data) throws -> ProviderError {
        struct Reply: Decodable {
            struct Reason: Decodable { let message: String }
            let error: Reason
        }
        let reply = try QuotaJSON.decode(Reply.self, from: data, what: LocalizedMessage("provider.payload.usage", ["provider": "OpenCode Go"]))
        return .vendor(LocalizedMessage("error.vendorReply", ["provider": "OpenCode Go", "reason": reply.error.message]))
    }
}
