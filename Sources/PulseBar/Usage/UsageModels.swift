import Foundation

/// 一次模型请求。各项 token 互不重叠，相加就是总量；`reasoning` 是 `output` 的一部分。
struct UsageEvent: Equatable, Sendable {
    var id: String
    var ts: Int64 // UTC 毫秒
    var sessionID: String
    var project: String?
    var model: String?
    var serviceTier: String?
    var input: Int
    var output: Int
    var reasoning: Int?
    var cacheRead: Int
    var cacheWrite5m: Int
    var cacheWrite1h: Int
    /// 计费渠道，见 `UsageChannel.code`；日志没写、认不出时为 nil。
    var channel: String?
    /// 生成 `output` 用了多少毫秒，不含等第一个 token 和执行工具的时间；日志没写时为 nil。
    var generationMs: Int?

    var isEmpty: Bool { input == 0 && output == 0 && cacheRead == 0 && cacheWrite5m == 0 && cacheWrite1h == 0 }
}

/// 文件某一刻的状态。
struct FileSignature: Equatable, Sendable {
    let size: Int64
    let mtime: Int64 // 纳秒
    let inode: UInt64

    init(_ st: stat) {
        size = Int64(st.st_size)
        mtime = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        inode = UInt64(st.st_ino)
    }

    init(path: String) throws {
        var st = stat()
        guard stat(path, &st) == 0 else { throw UsageError.posix(.fileStatus, errno) }
        self.init(st)
    }

    /// WAL 模式的库：开着时新内容先写进 -wal，主文件不变，所以有 -wal 就看它。`main` 是主文件的状态。
    static func database(_ path: String, main: FileSignature) -> FileSignature {
        (try? FileSignature(path: path + "-wal")) ?? main
    }

    init?(encoded: String) {
        let parts = encoded.split(separator: ":")
        guard parts.count == 3, let size = Int64(parts[0]), let mtime = Int64(parts[1]), let inode = UInt64(parts[2]) else { return nil }
        self.size = size
        self.mtime = mtime
        self.inode = inode
    }

    var encoded: String { "\(size):\(mtime):\(inode)" }
}

/// 一份日志。`id` 在压缩、归档后保持不变。
struct UsageLog: Sendable {
    let source: UsageSource
    let id: String
    let path: String
    let signature: FileSignature
}

/// 上次成功读取后的进度。
struct LogProgress: Equatable, Sendable {
    var path: String
    /// nil 表示下轮必须重读。
    var signature: FileSignature?
    var offset: Int64 = 0
    var tailHash: String?
    var resumeState: String?
    var badLines: Int = 0
    var parserVersion: Int
}

struct LogReadResult: Sendable {
    /// true：替换这份日志的全部旧结果；false：在旧结果上追加。
    let replacesAll: Bool
    let events: [UsageEvent]
    let progress: LogProgress
}

enum UsageError: LocalizedMessageError {
    enum Operation {
        case fileStatus, openLog, readLog
        case readDirectory(String)
    }

    case posix(Operation, Int32)
    case sqlite(String)
    case changedWhileReading
    case incompleteZstd
    case zstd(LocalizedMessage)
    case walWithoutShm
    case malformed(LocalizedMessage)

    var message: LocalizedMessage {
        switch self {
        case let .posix(operation, code):
            let reason = String(cString: strerror(code))
            switch operation {
            case .fileStatus: return LocalizedMessage("error.usage.fileStatus", ["reason": reason])
            case .openLog: return LocalizedMessage("error.usage.openLog", ["reason": reason])
            case .readLog: return LocalizedMessage("error.usage.readLog", ["reason": reason])
            case let .readDirectory(path): return LocalizedMessage("error.usage.readDirectory", ["path": path, "reason": reason])
            }
        case let .sqlite(reason): return LocalizedMessage("error.usage.database", ["reason": reason])
        case .changedWhileReading: return LocalizedMessage("error.usage.changedWhileReading")
        case .incompleteZstd: return LocalizedMessage("error.usage.incompleteZstd")
        case let .zstd(reason): return LocalizedMessage("error.usage.zstd", ["reason": reason])
        case .walWithoutShm: return LocalizedMessage("error.usage.walWithoutShm")
        case let .malformed(what): return LocalizedMessage("error.usage.malformed", ["what": what])
        }
    }
}
