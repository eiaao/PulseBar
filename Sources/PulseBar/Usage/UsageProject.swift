import Foundation

/// 一次请求算在哪个项目里。
enum UsageProject: Hashable, Sendable {
    /// 项目目录的完整路径。
    case path(String)
    /// 本机的日志没有写目录，例如 agy。
    case unknown
    /// 别的电脑同步来的：协议不传项目。
    case remote

    var path: String? { if case let .path(path) = self { path } else { nil } }

    /// Claude Code 建的工作树算在原项目里：`…/App/.claude/worktrees/fix/src` 就是 `…/App`。日志里写着空目录的，等于没写。
    static func root(of directory: String?) -> String? {
        guard let directory, !directory.isEmpty else { return nil }
        guard let worktree = directory.range(of: "/.claude/worktrees/"), worktree.lowerBound > directory.startIndex else { return directory }
        return String(directory[..<worktree.lowerBound])
    }

    /// 界面上的短名：路径的最后一段；几个项目重名时往上多带几段，直到分得清，例如 `shop/web` 和 `blog/web`。
    static func names(_ paths: [String], home: String = NSHomeDirectory()) -> [String: String] {
        var names: [String: String] = [:]
        var pending = paths.filter { $0 != home }.map { (path: $0, parts: $0.split(separator: "/")) }
        for path in paths where path == home { names[path] = "~" }
        var depth = 1
        while !pending.isEmpty {
            let groups = Dictionary(grouping: pending) { $0.parts.suffix(depth).joined(separator: "/") }
            pending = []
            for (name, items) in groups {
                for item in items {
                    if item.parts.count < depth || item.parts.isEmpty { names[item.path] = item.path } // 整条路径都用上了
                    else if items.count == 1 { names[item.path] = name }
                    else { pending.append(item) }
                }
            }
            depth += 1
        }
        return names
    }

    /// 导出用的短名：界面上要写出整条路径才分得清的，改成最后一段加编号，例如 `repo (1)`、`repo (2)`，不把路径写进文件。
    static func exportNames(_ paths: [String], home: String = NSHomeDirectory()) -> [String: String] {
        var names = names(paths, home: home)
        for path in paths.sorted() where path != home {
            let parts = path.split(separator: "/")
            guard parts.count > 1, names[path]!.split(separator: "/").count == parts.count else { continue }
            names[path] = (1...).lazy.map { "\(parts.last!) (\($0))" }.first { !names.values.contains($0) }!
        }
        return names
    }
}

/// 一个项目在一段时间里的用量。
struct UsageProjectRow: Identifiable, Equatable, Sendable {
    let project: UsageProject
    /// 目录的短名；没有目录的为空，由界面写明原因。
    let name: String?
    var totals: UsageTotals
    var id: UsageProject { project }

    @MainActor var title: String {
        switch project {
        case .path: name ?? ""
        case .unknown: t("usage.project.unknown")
        case .remote: t("usage.project.remote")
        }
    }

    /// 悬停时的说明：完整路径，或者为什么没有项目。
    @MainActor var tip: String {
        switch project {
        case let .path(path): (path as NSString).abbreviatingWithTildeInPath
        case .unknown: t("usage.project.unknownHint")
        case .remote: t("usage.project.remoteHint")
        }
    }
}
