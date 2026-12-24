import Foundation

/// 一次请求算在哪个项目里。
enum UsageProject: Hashable, Sendable {
    /// 项目目录的完整路径。
    case path(String)
    /// 本机的日志没有写目录，例如 agy。
    case unknown
    /// 别的电脑同步来的：协议不传项目。
    case remote

    /// Claude Code 建的工作树算在原项目里：`…/App/.claude/worktrees/fix/src` 就是 `…/App`。
    static func root(of directory: String?) -> String? {
        guard let directory, let worktree = directory.range(of: "/.claude/worktrees/"), worktree.lowerBound > directory.startIndex else { return directory }
        return String(directory[..<worktree.lowerBound])
    }
}
