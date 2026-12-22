import Foundation

/// Antigravity：只调用官方 CLI `agy usage --json`，不直接读私有接口（Google 条款限制）。
struct AntigravityProvider: QuotaProvider {
    static let candidates = ["~/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]

    let descriptor = ProviderDescriptor(
        id: "antigravity",
        name: "Antigravity",
        brandID: "antigravity",
        kind: .subscription,
        summary: "Gemini 池与 Claude 池的 5 小时、每周额度",
        access: .localCredential(disclosures: [
            AccessDisclosure(kind: .command, title: "运行官方 CLI：agy usage --json",
                             detail: "在 PulseBar 的专用目录里运行，25 秒超时，并关闭 agy 的自动更新。登录状态由 agy 自己管理，PulseBar 不读取任何令牌。"),
        ]),
        regions: [],
        options: [],
        toolCandidates: AntigravityProvider.candidates
    )

    func fetch(_ context: ProviderContext) async throws -> ProviderSnapshot {
        guard let tool = CLIRunner.findTool(custom: context.source.toolPath, candidates: Self.candidates) else {
            throw ProviderError.notConfigured("没有找到 agy：先安装 Antigravity CLI，或在管理页里指定 agy 的路径")
        }
        let result = try await CLIRunner.run(
            tool, ["usage", "--json"],
            workingDirectory: QuotaPaths.probeDirectory,
            environment: ["AGY_CLI_DISABLE_AUTO_UPDATE": "true"],
            timeout: 25
        )
        guard result.exitCode == 0 else {
            let message = (result.stderrText + result.stdoutText).trimmingCharacters(in: .whitespacesAndNewlines)
            throw ProviderError.toolFailed("agy usage 退出码 \(result.exitCode)：\(message.prefix(200))")
        }
        return try parse(result.stdoutText, now: context.now)
    }

    struct Output: Decodable {
        struct Command: Decodable { struct DataBlock: Decodable { let groups: [Group]? }; let data: DataBlock? }
        struct Group: Decodable { let buckets: [Bucket]? }
        struct Bucket: Decodable {
            let bucketId: String?
            let id: String?
            let remainingFraction: Double?
            let remaining_fraction: Double?
            let resetTime: String?
            let reset_time: String?
            let disabled: Bool?
        }
        let status: String?
        let error: String?
        let command: Command?
        let groups: [Group]?
    }

    /// 输出前面可能夹杂提示文字，取最后一行 JSON。
    func parse(_ text: String, now: Date) throws -> ProviderSnapshot {
        guard let line = text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) })
            .last(where: { $0.hasPrefix("{") }) else {
            throw ProviderError.responseChanged("agy 没有输出 JSON")
        }
        let output = try QuotaJSON.decode(Output.self, from: Data(line.utf8), what: "agy usage 输出")
        if output.status?.uppercased() == "ERROR" {
            let message = output.error ?? "agy 报错"
            if message.range(of: "sign in|signed in|login|unauthenticated|expired", options: [.regularExpression, .caseInsensitive]) != nil {
                throw ProviderError.authExpired("Antigravity 未登录或登录已过期：在终端运行一次 agy 完成登录")
            }
            throw ProviderError.toolFailed(message)
        }
        let groups = output.command?.data?.groups ?? output.groups ?? []
        var byID: [String: Output.Bucket] = [:]
        for bucket in groups.flatMap({ $0.buckets ?? [] }) where bucket.disabled != true {
            guard let id = bucket.bucketId ?? bucket.id, byID[id] == nil else { continue }
            byID[id] = bucket
        }
        let specs: [(String, String, TimeInterval)] = [
            ("gemini-5h", "Gemini 5 小时", 5 * 3600),
            ("gemini-weekly", "Gemini 每周", 7 * 86400),
            ("3p-5h", "Claude 池 5 小时", 5 * 3600),
            ("3p-weekly", "Claude 池每周", 7 * 86400),
            ("gemini-argon-wtu-weekly", "Argon 每周", 7 * 86400),
        ]
        var snapshot = ProviderSnapshot(fetchedAt: now)
        for (id, label, duration) in specs {
            // 没有剩余比例的桶直接丢掉，不当作 0%。
            guard let bucket = byID[id], let fraction = bucket.remainingFraction ?? bucket.remaining_fraction else { continue }
            snapshot.windows.append(QuotaWindow(
                id: id, label: label, usedPercent: (1 - fraction) * 100,
                resetsAt: QuotaDates.iso(bucket.resetTime ?? bucket.reset_time).flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil },
                duration: duration))
        }
        if snapshot.windows.isEmpty {
            throw ProviderError.responseChanged("agy usage 里没有认识的额度（bucketId）")
        }
        return snapshot
    }
}
