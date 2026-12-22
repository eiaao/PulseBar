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
        guard stat(path, &st) == 0 else { throw UsageError.posix("读取文件状态", errno) }
        self.init(st)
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

enum UsageError: LocalizedError {
    case posix(String, Int32)
    case sqlite(String)
    case changedWhileReading
    case incompleteZstd
    case zstd(String)
    case walWithoutShm
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case let .posix(what, code): return "\(what)失败：\(String(cString: strerror(code)))"
        case let .sqlite(message): return "数据库错误：\(message)"
        case .changedWhileReading: return "读取时文件被改动，下轮重试"
        case .incompleteZstd: return "压缩文件不完整，下轮重试"
        case let .zstd(message): return "解压失败：\(message)"
        case .walWithoutShm: return "agy 数据库暂时不能安全读取，下轮重试"
        case let .malformed(what): return "格式无法识别：\(what)"
        }
    }
}
