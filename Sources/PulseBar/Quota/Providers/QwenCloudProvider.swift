import Foundation

/// Qwen Cloud 的 Token Plan 个人版：只调用官方 CLI `qwencloud`，登录由它自己管。
/// 文档：https://docs.qwencloud.com/api-reference/preparation/cli.md ；输出格式见 https://github.com/QwenCloud/qwencloud-cli 的 src/types/tokenplan-subscription.ts
struct QwenCloudProvider: QuotaProvider {
    static let candidates = ["/opt/homebrew/bin/qwencloud", "/usr/local/bin/qwencloud", "~/.npm-global/bin/qwencloud", "~/.local/bin/qwencloud"]

    let descriptor = ProviderDescriptor(
        id: "qwencloud",
        name: "Qwen Cloud",
        brandID: "qwen",
        kind: .subscription,
        category: .chinaPlan,
        summary: LocalizedMessage("provider.qwencloud.summary"),
        access: .localCredential(disclosures: { _ in [
            AccessDisclosure(kind: .command, title: LocalizedMessage("provider.cli.title", ["command": "qwencloud subscription tokenplan status"]), detail: LocalizedMessage("provider.qwencloud.detail")),
        ] }),
        regions: [],
        options: [],
        toolCandidates: QwenCloudProvider.candidates,
        keywords: ["通义千问", "千问", "qwencloud"], // i18n:allow
        suggestedRefreshMinutes: 10
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        guard let tool = CLIRunner.findTool(custom: context.source.toolPath, candidates: Self.candidates + CLIRunner.nvmCandidates("qwencloud")) else {
            throw ProviderError.notConfigured(LocalizedMessage("provider.cli.notFound", ["tool": "qwencloud", "install": "npm install -g @qwencloud/qwencloud-cli", "login": Self.login]))
        }
        let result = try await CLIRunner.run(tool, ["subscription", "tokenplan", "status", "--edition", "individual", "--format", "json"],
                                             workingDirectory: QuotaPaths.probeDirectory, timeout: 30)
        guard result.exitCode == 0 else { throw failure(result) }
        return try parse(result.stdout, now: Date())
    }

    private static let login = "qwencloud login"

    /// 原因是 stderr 里的 JSON；退出码 2 是没登录或登录过期。
    func failure(_ result: CLIResult) -> ProviderError {
        struct Reply: Decodable {
            struct Reason: Decodable { let message: String }
            let error: Reason
        }
        if result.exitCode == 2 { return .authExpired(LocalizedMessage("provider.cli.signedOut", ["provider": "qwencloud", "command": Self.login])) }
        let reason = (try? JSONDecoder().decode(Reply.self, from: result.stderr))?.error.message ?? result.failureText
        return .toolFailed(LocalizedMessage("error.vendorReply", ["provider": "qwencloud", "reason": reason]))
    }

    struct Output: Decodable {
        struct Edition: Decodable {
            struct Tier: Decodable {
                let windowType: String
                /// 0–100；读不到时是 null。
                let usedPct: Double?
                let resetAt: String?
            }
            struct Diagnostic: Decodable { let errorMessage: String }
            let status: String
            let name: String?
            let tiers: [Tier]
            let diagnostics: [Diagnostic]
        }
        let individual: Edition
    }

    func parse(_ data: Data, now: Date) throws -> ProviderSnapshot {
        let plan = try QuotaJSON.decode(Output.self, from: data, what: LocalizedMessage("provider.payload.output", ["command": "qwencloud subscription tokenplan status"])).individual
        if plan.status == "not_subscribed" { throw ProviderError.vendor(LocalizedMessage("provider.qwencloud.noPlan")) }
        var snapshot = ProviderSnapshot(plan: plan.name, fetchedAt: now)
        for tier in plan.tiers {
            guard let used = tier.usedPct else { continue }
            let (label, duration): (String, TimeInterval?) = switch tier.windowType {
            case "five_hour": ("window.fiveHour", 5 * 3600)
            case "weekly": ("window.weekly", 7 * 86400)
            case "monthly": ("window.monthly", nil)
            default: ("window.generic", nil)
            }
            snapshot.windows.append(QuotaWindow(id: tier.windowType, label: LocalizedMessage(label), usedPercent: used, resetsAt: QuotaDates.iso(tier.resetAt), duration: duration))
        }
        if snapshot.windows.isEmpty {
            throw ProviderError.vendor(plan.diagnostics.first.map { LocalizedMessage("error.vendorReply", ["provider": "qwencloud", "reason": $0.errorMessage]) }
                ?? LocalizedMessage("provider.cli.noQuota", ["provider": "Qwen Cloud"]))
        }
        return snapshot
    }
}
