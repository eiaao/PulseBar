import Foundation

/// Muse Code：只调用官方 CLI `muse usage`，登录由 muse 自己管。
/// 命令见 https://dev.meta.ai/docs/muse-code/subscriptions.md ；`--json` 没写进文档，格式取自第三方样例，字段对不上就报错。
struct MuseProvider: QuotaProvider {
    /// 官方安装脚本放在第一个位置。
    static let candidates = ["~/.local/bin/muse", "/opt/homebrew/bin/muse", "/usr/local/bin/muse"]

    let descriptor = ProviderDescriptor(
        id: "muse",
        name: "Muse Code",
        brandID: "muse",
        kind: .subscription,
        category: .codingTool,
        summary: LocalizedMessage("provider.muse.summary"),
        access: .localCredential(disclosures: { _ in [
            AccessDisclosure(kind: .command, title: LocalizedMessage("provider.cli.title", ["command": "muse usage --json"]), detail: LocalizedMessage("provider.muse.detail")),
        ] }),
        regions: [],
        options: [],
        toolCandidates: MuseProvider.candidates,
        keywords: ["Meta"],
        suggestedRefreshMinutes: 10
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        guard let tool = CLIRunner.findTool(custom: context.source.toolPath, candidates: Self.candidates) else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.muse.notFound"))
        }
        // 旧版没有 usage 命令，会把它当成一句提问发出去：先看命令列表。
        guard Self.hasUsageCommand(try await run(tool, ["--help"]).stdoutText) else { throw ProviderError.notConfigured(LocalizedMessage("provider.muse.outdated")) }
        return try parse(await run(tool, ["usage", "--json"]), now: Date())
    }

    private func run(_ tool: String, _ arguments: [String]) async throws -> CLIResult {
        try await CLIRunner.run(tool, arguments, workingDirectory: QuotaPaths.probeDirectory,
                                environment: ["MUSE_NO_AUTO_UPDATE": "1", "MUSE_LOGIN": "0", "NO_COLOR": "1"], timeout: 30)
    }

    static func hasUsageCommand(_ help: String) -> Bool { help.contains(#/(?m)^ +usage +\S/#) }

    struct Output: Decodable {
        struct Allowance: Decodable {
            struct Window: Decodable {
                /// 0–100，超额时可能更大。
                let usedPercent: Double
                let resetsAtMs: Double?
            }
            let tier: String?
            /// 5 小时那一个。
            let window, weekly: Window?
        }
        let allowance: Allowance?
        /// 没有额度时的原因，如 `no_allowance`。
        let reason: String?
    }

    func parse(_ result: CLIResult, now: Date) throws -> ProviderSnapshot {
        if result.stderrText.localizedCaseInsensitiveContains("not logged in") {
            throw ProviderError.authExpired(LocalizedMessage("provider.cli.signedOut", ["provider": "muse", "command": "muse login"]))
        }
        guard !result.stdout.isEmpty else { throw ProviderError.toolFailed(LocalizedMessage("error.vendorReply", ["provider": "muse", "reason": result.failureText])) }
        let output = try QuotaJSON.decode(Output.self, from: result.stdout, what: LocalizedMessage("provider.payload.output", ["command": "muse usage --json"]))
        var snapshot = ProviderSnapshot(plan: output.allowance?.tier, fetchedAt: now)
        for (id, label, window, duration) in [("5h", "window.fiveHour", output.allowance?.window, 5 * 3600.0), ("weekly", "window.weekly", output.allowance?.weekly, 7 * 86400)] {
            guard let window else { continue }
            snapshot.windows.append(QuotaWindow(id: id, label: LocalizedMessage(label), usedPercent: window.usedPercent, resetsAt: QuotaDates.epochMillis(window.resetsAtMs), duration: duration))
        }
        if snapshot.windows.isEmpty {
            throw ProviderError.vendor(output.reason.map { LocalizedMessage("provider.muse.noAllowance", ["reason": $0]) } ?? LocalizedMessage("provider.cli.noQuota", ["provider": "Muse Code"]))
        }
        return snapshot
    }
}
