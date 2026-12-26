import CryptoKit
import Foundation
import libzstd

/// 把字节流切成完整的行；最后没有换行的半行不交出去。
struct LineSplitter {
    private var pending: [UInt8] = []
    /// 已交出的最后一个完整行的结尾位置。
    private(set) var consumed: Int64

    init(start: Int64) { consumed = start }

    /// `body` 收到一行（不含换行）和它的起始位置。
    mutating func feed(_ chunk: UnsafeRawBufferPointer, _ body: (UnsafeRawBufferPointer, Int64) throws -> Void) rethrows {
        guard let base = chunk.baseAddress else { return }
        var start = 0
        while start < chunk.count, let hit = memchr(base + start, 0x0A, chunk.count - start) {
            let end = base.distance(to: UnsafeRawPointer(hit))
            let lineStart = consumed
            if pending.isEmpty {
                consumed += Int64(end - start + 1)
                try body(UnsafeRawBufferPointer(rebasing: chunk[start..<end]), lineStart)
            } else {
                pending.append(contentsOf: chunk[start..<end])
                consumed += Int64(pending.count + 1)
                try pending.withUnsafeBytes { try body($0, lineStart) }
                pending.removeAll(keepingCapacity: true)
            }
            start = end + 1
        }
        if start < chunk.count { pending.append(contentsOf: chunk[start...]) }
    }
}

enum JSONLReader {
    private static let chunkSize = 1 << 20
    private static let tailLength: Int64 = 1024

    /// 打开那一刻的文件。只读到当时的大小，之后追加的内容留给下一轮。
    final class OpenFile {
        let fd: Int32
        let signature: FileSignature

        init(path: String) throws {
            fd = open(path, O_RDONLY)
            guard fd >= 0 else { throw UsageError.posix(.openLog, errno) }
            var st = stat()
            guard fstat(fd, &st) == 0 else {
                let code = errno
                close(fd)
                throw UsageError.posix(.fileStatus, code)
            }
            signature = FileSignature(st)
        }

        deinit { close(fd) }

        /// 从 `start` 读到打开时的大小。中途读不到说明文件被截断。
        func read(from start: Int64, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: JSONLReader.chunkSize, alignment: 16)
            defer { buffer.deallocate() }
            var position = start
            while position < signature.size {
                let want = Int(min(Int64(buffer.count), signature.size - position))
                let got = pread(fd, buffer.baseAddress, want, position)
                if got < 0 { throw UsageError.posix(.readLog, errno) }
                if got == 0 { throw UsageError.changedWhileReading }
                try body(UnsafeRawBufferPointer(start: buffer.baseAddress, count: got))
                position += Int64(got)
            }
        }

        /// `offset` 之前 1 KB 的哈希，用来确认续读位置前的内容没变。
        func tailHash(before offset: Int64) throws -> String {
            let start = max(0, offset - JSONLReader.tailLength)
            var bytes = [UInt8](repeating: 0, count: Int(offset - start))
            let got = pread(fd, &bytes, bytes.count, start)
            guard got == bytes.count else { throw UsageError.changedWhileReading }
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// 能否从上次的位置接着读：同一个文件、只变长、续读点前的内容没变。
    static func canResume(_ file: OpenFile, path: String, from old: LogProgress, version: Int) throws -> Bool {
        guard old.parserVersion == version, old.path == path, old.offset > 0,
              let before = old.signature, before.inode == file.signature.inode,
              file.signature.size > before.size, let tail = old.tailHash else { return false }
        return try file.tailHash(before: old.offset) == tail
    }

    /// 读上次之后新增的完整行。`state` 是跨行、跨轮都要记住的东西，`line` 按行更新它并交出用量；抛错的行只计数，其余照常统计。
    static func read<State: Codable>(
        _ log: UsageLog, previous: LogProgress?, state initial: State, _ line: (Data, inout State) throws -> UsageEvent?,
        where matches: (UnsafeRawBufferPointer) -> Bool
    ) throws -> LogReadResult {
        let version = log.source.parserVersion
        let file = try OpenFile(path: log.path)
        let resume = try previous.flatMap { try canResume(file, path: log.path, from: $0, version: version) ? $0 : nil }
        var state = try resume.map { try JSONDecoder().decode(State.self, from: Data($0.resumeState!.utf8)) } ?? initial
        var badLines = resume?.badLines ?? 0
        var events: [UsageEvent] = []
        var splitter = LineSplitter(start: resume?.offset ?? 0)
        try file.read(from: splitter.consumed) { chunk in
            splitter.feed(chunk) { bytes, _ in
                guard matches(bytes) else { return }
                do {
                    if let event = try line(bytes.data, &state), !event.isEmpty { events.append(event) }
                } catch {
                    badLines += 1
                }
            }
        }
        return LogReadResult(
            replacesAll: resume == nil, events: events,
            progress: LogProgress(
                path: log.path, signature: file.signature, offset: splitter.consumed, tailHash: try file.tailHash(before: splitter.consumed),
                resumeState: String(decoding: try JSONEncoder().encode(state), as: UTF8.self), badLines: badLines, parserVersion: version
            )
        )
    }

    /// 逐行读取整个 `.zst`；没有完整解压到结尾就抛错。
    static func readZstd(_ file: OpenFile, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        guard let stream = ZSTD_createDStream() else { throw UsageError.zstd(LocalizedMessage("error.usage.zstdUnavailable")) }
        defer { ZSTD_freeDStream(stream) }
        let out = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { out.deallocate() }
        var remaining = 1 // 0 表示当前压缩帧已完整结束
        try file.read(from: 0) { chunk in
            var input = ZSTD_inBuffer(src: chunk.baseAddress, size: chunk.count, pos: 0)
            var outputFull = false
            while input.pos < input.size || outputFull {
                var output = ZSTD_outBuffer(dst: out.baseAddress, size: out.count, pos: 0)
                remaining = ZSTD_decompressStream(stream, &output, &input)
                if ZSTD_isError(remaining) != 0 { throw UsageError.zstd(.verbatim(String(cString: ZSTD_getErrorName(remaining)))) }
                outputFull = output.pos == output.size && remaining != 0
                try body(UnsafeRawBufferPointer(start: out.baseAddress, count: output.pos))
            }
        }
        guard remaining == 0 else { throw UsageError.incompleteZstd }
    }
}

extension UnsafeRawBufferPointer {
    /// 前 `limit` 个字节里是否含有 `needle`。先用它筛掉无关的行，再做 JSON 解析。
    func contains(_ needle: StaticString, within limit: Int = .max) -> Bool {
        guard let baseAddress else { return false }
        return memmem(baseAddress, Swift.min(count, limit), needle.utf8Start, needle.utf8CodeUnitCount) != nil
    }

    var data: Data { Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: baseAddress!), count: count, deallocator: .none) }
}

enum UsageTime {
    /// 日志里的 ISO 8601 时间转成 UTC 毫秒。
    static func milliseconds(_ text: String) throws -> Int64 {
        let date = try (try? Date(text, strategy: fractional)) ?? Date(text, strategy: whole)
        return Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let whole = Date.ISO8601FormatStyle()
}
