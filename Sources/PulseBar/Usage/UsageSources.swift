import Foundation

/// 一个用量来源。内置的几个应用自己发现，其余由用户在配置页添加；各算各的，互不去重。
struct UsageSource: Codable, Hashable, Identifiable, Sendable {
    /// 日志格式，决定用哪个读取器。
    enum Kind: String, Codable, Sendable {
        case claude, codex, agy, copilot, kimi, opencode
    }

    /// 数据库 `source` 列的值，添加后不变。
    let id: String
    let kind: Kind
    var name: String
    /// 图标和品牌色用的 ID。
    var brandID: String
    /// 工具的数据目录，例如 `~/.claude`。
    let root: String

    /// 解析规则改变时加一：现存日志会整份重读并替换旧结果。
    var parserVersion: Int {
        switch kind {
        case .codex: 3
        case .opencode, .kimi, .copilot: 2 // 加上渠道和生成耗时
        case .claude, .agy: 1
        }
    }

    var isBuiltIn: Bool { Kind(rawValue: id) != nil }

    static func builtIn(home: URL = .homeDirectory, environment: [String: String] = ProcessInfo.processInfo.environment) -> [UsageSource] {
        [
            UsageSource(id: "claude", kind: .claude, name: "Claude Code", brandID: "claude", root: home.appending(path: ".claude").path),
            UsageSource(id: "codex", kind: .codex, name: "Codex", brandID: "codex", root: CodexProvider.defaultRoot(home: home, environment: environment)),
            UsageSource(id: "agy", kind: .agy, name: "Antigravity CLI", brandID: "antigravity", root: home.appending(path: ".gemini/antigravity-cli").path),
            UsageSource(id: "copilot", kind: .copilot, name: "Copilot CLI", brandID: "copilot", root: root(environment["COPILOT_HOME"], default: home.appending(path: ".copilot"))),
            UsageSource(id: "kimi", kind: .kimi, name: "Kimi Code", brandID: "kimi", root: root(environment["KIMI_CODE_HOME"], default: home.appending(path: ".kimi-code"))),
            UsageSource(id: "opencode", kind: .opencode, name: "OpenCode", brandID: "opencode",
                        root: root(environment["XDG_DATA_HOME"], default: home.appending(path: ".local/share")) + "/opencode"),
        ]
    }

    /// 工具允许用环境变量换数据目录；没设或设成空的就是默认位置。
    private static func root(_ custom: String?, default url: URL) -> String {
        guard let custom, !custom.isEmpty else { return url.path }
        return URL(filePath: QuotaPaths.expand(custom)).standardizedFileURL.path
    }
}

/// 用户的来源配置，存于 `usage-sources.json`。
struct UsageSourceConfig: Codable, Equatable, Sendable {
    var disabled: Set<String> = []
    var custom: [UsageSource] = []

    static var defaultURL: URL { QuotaPaths.support.appending(path: "usage-sources.json") }

    func all(home: URL = .homeDirectory) -> [UsageSource] { UsageSource.builtIn(home: home) + custom }
    func enabled(home: URL = .homeDirectory) -> [UsageSource] { all(home: home).filter { !disabled.contains($0.id) } }

    /// 目录只在这里检查一次。自定义来源目前都是 Claude Code 格式。
    mutating func add(path: String, name: String, brandID: String, home: URL = .homeDirectory) throws {
        let expanded = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        let root = URL(filePath: expanded).standardizedFileURL
        guard let directory = Self.projectsID(root.path) else { throw UsageSourceError.noProjects }
        if let same = all(home: home).first(where: { $0.kind == .claude && Self.projectsID($0.root) == directory }) {
            throw UsageSourceError.duplicate(same.name)
        }
        custom.append(UsageSource(
            id: UUID().uuidString, kind: .claude, name: Self.cleaned(name, fallback: root.lastPathComponent), brandID: brandID, root: root.path
        ))
    }

    mutating func update(_ id: String, name: String, brandID: String) {
        for index in custom.indices where custom[index].id == id {
            custom[index].name = Self.cleaned(name, fallback: (custom[index].root as NSString).lastPathComponent)
            custom[index].brandID = brandID
        }
    }

    mutating func remove(_ id: String) {
        custom.removeAll { $0.id == id }
        disabled.remove(id)
    }

    private static func cleaned(_ name: String, fallback: String) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? fallback : name
    }

    /// `projects` 目录在磁盘上的身份：符号链接、大小写不同的写法都算同一个。不是目录时为 nil。
    private static func projectsID(_ root: String) -> [UInt64]? {
        var st = stat()
        guard stat(root + "/projects", &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { return nil }
        return [UInt64(bitPattern: Int64(st.st_dev)), UInt64(st.st_ino)]
    }

    // MARK: - 存取

    /// 没有文件表示从未改过配置：正式版读全部内置来源；发布演练版默认全关，手动打开也不读这台电脑的日志。
    static func load(from url: URL = defaultURL, dataName: String = QuotaPaths.dataName) -> UsageSourceConfig {
        let initial = UsageSourceConfig(disabled: dataName == "PulseBar" ? [] : Set(UsageSource.builtIn().map(\.id)))
        guard FileManager.default.fileExists(atPath: url.path) else { return initial }
        do {
            return try JSONDecoder().decode(UsageSourceConfig.self, from: Data(contentsOf: url))
        } catch {
            // 与额度来源一致：先改名保留原文件，避免下次保存把它覆盖掉。
            let backup = url.deletingPathExtension().appendingPathExtension("broken-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: url, to: backup)
            NSLog("PulseBar: cannot read usage-sources.json (\(error)), renamed it to \(backup.lastPathComponent)")
            return initial
        }
    }

    func save(to url: URL = defaultURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

enum UsageSourceError: LocalizedMessageError, Equatable {
    case noProjects
    case duplicate(String)

    var message: LocalizedMessage {
        switch self {
        case .noProjects: return LocalizedMessage("usageSources.noProjects")
        case let .duplicate(name): return LocalizedMessage("usageSources.duplicate", ["source": name])
        }
    }
}
