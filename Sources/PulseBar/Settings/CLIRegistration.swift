import Foundation

/// 链接指向包内固定位置，原地更新整个 .app 后仍指向新版。不改 PATH 或 shell 配置。
struct CLIRegistration {
    enum State { case available, installed, conflict, unavailable }
    let link, tool: URL

    init(home: URL = QuotaPaths.home, app: URL = Bundle.main.bundleURL) {
        link = home.appending(path: ".local/bin/pulsebar")
        tool = app.appending(path: "Contents/Helpers/pulsebar")
    }

    var state: State {
        var info = stat()
        if lstat(link.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFLNK else { return .conflict }
            do {
                let destination = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
                return destination == tool.path ? .installed : .conflict
            } catch {
                return .unavailable
            }
        }
        guard errno == ENOENT, FileManager.default.isExecutableFile(atPath: tool.path) else { return .unavailable }
        return .available
    }

    func install() throws {
        guard state == .available else { throw CocoaError(.fileWriteFileExists) }
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        // symlink 本身也拒绝覆盖，检查之后才出现的同名文件仍会保留。
        guard symlink(tool.path, link.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    func remove() throws {
        guard state == .installed else { throw CocoaError(.fileWriteNoPermission) }
        guard unlink(link.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
}
