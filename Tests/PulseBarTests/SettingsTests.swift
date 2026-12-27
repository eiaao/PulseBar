import Foundation
import Testing
@testable import PulseBar

@Suite struct ProviderCatalogTests {
    /// 每家归在用户会去找的那一类；新增来源时在这里补上。
    @Test func everyProviderIsInItsCategory() {
        let groups = Dictionary(grouping: ProviderRegistry.all.map(\.descriptor), by: \.category).mapValues { $0.map(\.id) }
        #expect(groups == [
            .codingTool: ["claude", "codex", "antigravity", "grokbot", "grokcli", "copilot", "factory", "opencodego", "commandcode", "qoder", "muse"],
            .chinaPlan: ["kimi", "glm", "minimax", "mimo", "ark", "stepfun", "bailian", "qwencloud"],
            .modelAPI: ["openaiapi", "claudeapi", "moonshot", "deepseek", "openrouter", "ollama", "mistral", "xai", "sakana"],
        ])
    }

    /// 读本机登录的来源都要能判断装没装，否则永远不会出现在“在这台电脑上找到”里。
    @Test func everyLocalLoginCanBeFound() {
        for descriptor in ProviderRegistry.all.map(\.descriptor) where descriptor.readsLocalLogin {
            #expect(descriptor.defaultRoot != nil || !descriptor.toolCandidates.isEmpty || !descriptor.installPaths.isEmpty, "\(descriptor.id)")
        }
    }

    /// 只看在不在：读不了的目录、不能读的程序也算装了，程序不会被运行。
    @Test func findingAnInstallReadsAndRunsNothing() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "pb-found-\(UUID().uuidString)")
        let folder = home.appending(path: "tool-data"), tool = home.appending(path: "pb-found-tool"), marker = home.appending(path: "ran")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: tool.path)
        defer { try? FileManager.default.removeItem(at: home) }

        func isInstalled(root: String? = nil, tools: [String] = [], paths: [String] = []) -> Bool {
            ProviderDescriptor(id: "stub", name: "Stub", brandID: "claude", kind: .subscription, category: .codingTool, summary: .verbatim(""),
                               access: .localCredential(disclosures: { _ in [] }), regions: [], options: [], toolCandidates: tools, defaultRoot: root, installPaths: paths).isInstalled
        }
        #expect(isInstalled(root: folder.path))
        #expect(isInstalled(paths: [folder.path]))
        #expect(isInstalled(tools: [tool.path]))
        #expect(!isInstalled(root: home.path + "/missing", tools: [home.path + "/pb-missing-tool"], paths: [home.path + "/missing"]))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
}
