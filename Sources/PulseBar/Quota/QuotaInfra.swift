import Foundation
import Security
import SQLite3

// MARK: - 路径

enum QuotaPaths {
    /// 数据目录和钥匙串条目用的名字。只有发布演练版会在 Info.plist 里写另一个，和正式版分开。
    static let dataName = Bundle.main.object(forInfoDictionaryKey: "PulseBarDataName") as? String ?? "PulseBar"

    static let home = FileManager.default.homeDirectoryForCurrentUser

    /// `PULSEBAR_SUPPORT_DIR` 只用于截图和调试：指向一个临时目录，不碰真实的来源列表。
    static var support: URL {
        if let dir = ProcessInfo.processInfo.environment["PULSEBAR_SUPPORT_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(dataName, isDirectory: true)
    }

    /// 跑官方 CLI 的专用目录，避免 CLI 对“当前目录”弹信任提示。
    static var probeDirectory: URL { support.appendingPathComponent("Probe", isDirectory: true) }

    /// 显示用：主目录写成 `~`。
    static func abbreviate(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    static func expand(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }
}

// MARK: - HTTP

struct HTTPResult: Sendable {
    let data: Data
    let response: HTTPURLResponse
    var status: Int { response.statusCode }
    var host: String { response.url?.host ?? "?" }
}

enum HTTP {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    static func get(_ url: URL, headers: [String: String], timeout: TimeInterval = 20) async throws -> HTTPResult {
        try await send(URLRequest(url: url), headers: headers, timeout: timeout)
    }

    static func post(_ url: URL, headers: [String: String], body: Data, timeout: TimeInterval = 20) async throws -> HTTPResult {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        return try await send(request, headers: headers, timeout: timeout)
    }

    private static func send(_ request: URLRequest, headers: [String: String], timeout: TimeInterval) async throws -> HTTPResult {
        var request = request
        let url = request.url!
        request.timeoutInterval = timeout
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw ProviderError.network(LocalizedMessage("error.network.notHTTP", ["host": url.host ?? "?"]))
            }
            return HTTPResult(data: data, response: http)
        } catch let error as URLError {
            throw ProviderError.network(describe(error, host: url.host ?? "?"))
        }
    }

    /// 常见的网络错误用自己的说法：系统给的文字跟着系统语言走，不跟界面语言。
    static func describe(_ error: URLError, host: String) -> LocalizedMessage {
        let kind = switch error.code {
        case .notConnectedToInternet: "offline"
        case .timedOut: "timeout"
        case .cannotFindHost, .dnsLookupFailed: "dns"
        case .cannotConnectToHost, .networkConnectionLost: "refused"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid: "tls"
        default: "other"
        }
        return LocalizedMessage("error.network.\(kind)", ["host": host, "code": error.errorCode])
    }

    /// 2xx 返回 body；401/403 → 凭据失效；429 → 限流；其余 → HTTP 错误。
    static func requireOK(_ result: HTTPResult, authHint: LocalizedMessage) throws -> Data {
        switch result.status {
        case 200..<300: return result.data
        case 401, 403: throw ProviderError.authExpired(authHint)
        case 429: throw ProviderError.rateLimited(retryAt: retryAfter(result.response))
        default: throw ProviderError.http(status: result.status, host: result.host)
        }
    }

    /// `Retry-After` 可能是秒数或 HTTP 日期；缺失、非法、为 0 都按 5 分钟算。
    static func retryAfter(_ response: HTTPURLResponse, now: Date = Date()) -> Date {
        let fallback = now.addingTimeInterval(300)
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else {
            return fallback
        }
        if let seconds = Double(raw) { return seconds > 0 ? now.addingTimeInterval(seconds) : fallback }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = f.date(from: raw), date > now { return date }
        return fallback
    }
}

// MARK: - JSON 解码（入口校验只做这一次）

enum QuotaJSON {
    static func decode<T: Decodable>(_ type: T.Type, from data: Data, what: LocalizedMessage) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch let error as DecodingError {
            throw ProviderError.responseChanged(LocalizedMessage("error.payload", ["what": what, "problem": describe(error)]))
        }
    }

    private static func describe(_ error: DecodingError) -> LocalizedMessage {
        func path(_ ctx: DecodingError.Context) -> String {
            ctx.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")
        }
        switch error {
        case .keyNotFound(let key, let ctx): return LocalizedMessage("error.decode.missingField", ["field": "\(path(ctx)).\(key.stringValue)"])
        case .typeMismatch(_, let ctx), .valueNotFound(_, let ctx): return LocalizedMessage("error.decode.wrongType", ["field": path(ctx)])
        case .dataCorrupted(let ctx): return ctx.codingPath.isEmpty ? LocalizedMessage("error.decode.notJSON") : LocalizedMessage("error.decode.corrupted", ["field": path(ctx)])
        @unknown default: return LocalizedMessage("error.decode.unknown")
        }
    }
}

/// 余额和积分有时是数字，有时是数字字符串。字符串要完整匹配，Decimal(string:) 本身会接受数值前缀。
struct FlexDecimal: Decodable {
    let value: Decimal

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let raw = try? c.decode(String.self) {
            guard let amount = Self.parse(raw) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "invalid decimal amount")
            }
            value = amount
        } else {
            value = try c.decode(Decimal.self)
        }
    }

    static func parse(_ raw: String) -> Decimal? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard text.range(of: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
        return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
    }
}

/// 时间戳、百分比等也可能用字符串表示。
struct FlexNumber: Decodable, Equatable, Sendable {
    let value: Double

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let d = try? c.decode(Double.self) { value = d; return }
        let s = try c.decode(String.self)
        guard let d = Double(s.trimmingCharacters(in: .whitespaces)) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a number: \(s)")
        }
        value = d
    }
}

enum QuotaDates {
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// ISO 8601，小数秒可以是任意位数（Kimi 会给到纳秒）。
    static func iso(_ raw: String?) -> Date? {
        guard var s = raw?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if let dot = s.firstIndex(of: "."),
           let end = s[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            let digits = s[s.index(after: dot)..<end]
            s.replaceSubrange(s.index(after: dot)..<end, with: String(digits.prefix(3)).padding(toLength: 3, withPad: "0", startingAt: 0))
        }
        return fractional.date(from: s) ?? plain.date(from: s)
    }

    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    /// 按 UTC 算的本月 1 日零点。
    static func utcMonthStart(_ now: Date) -> Date { utc.dateInterval(of: .month, for: now)!.start }

    /// 毫秒时间戳；1970 年的“零值”当作没有。
    static func epochMillis(_ ms: Double?) -> Date? {
        guard let ms, ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    static func epochSeconds(_ s: Double?) -> Date? {
        guard let s, s > 0 else { return nil }
        return Date(timeIntervalSince1970: s)
    }
}

// MARK: - 跑命令（官方 CLI、/usr/bin/security）

struct CLIResult: Sendable {
    let stdout: Data
    let stderr: Data
    let exitCode: Int32
    var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
    var stderrText: String { String(decoding: stderr, as: UTF8.self) }
    /// 没有能认的错误时，拿标准错误里的原话当原因。标准输出里可能有账号，不带。
    var failureText: String {
        let text = stderrText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)
        return text.isEmpty ? "exit \(exitCode)" : String(text)
    }
}

/// 启动后还要在标准输入上问答的程序：逐条发 `requests`，答完就关掉标准输入，让程序自己退出。
struct CLIDialogue: Sendable {
    enum Progress { case waiting, next, finished }
    let requests: [Data]
    /// 参数是正在等第几条的回答，和到目前为止的全部标准输出。
    let progress: @Sendable (Int, Data) -> Progress
}

extension Data {
    /// 每行一个 JSON 的输出里，第一行符合条件的。别的消息和还没收全的行解不出来，跳过。
    func firstLine<Message: Decodable>(where matches: (Message) -> Bool) -> Data? {
        split(separator: UInt8(ascii: "\n")).first { (try? JSONDecoder().decode(Message.self, from: $0)).map(matches) == true }.map { Data($0) }
    }
}

enum CLIRunner {
    /// 带超时地运行一个程序：到时间先 SIGTERM，2 秒后还在就 SIGKILL。有 `dialogue` 时，答完 3 秒还没退出也这样结束它，结果照用。
    static func run(
        _ executable: String,
        _ arguments: [String],
        workingDirectory: URL? = nil,
        environment extra: [String: String] = [:],
        timeout: TimeInterval,
        dialogue: CLIDialogue? = nil
    ) async throws -> CLIResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                if let workingDirectory {
                    try? FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
                    process.currentDirectoryURL = workingDirectory
                }
                var env = ProcessInfo.processInfo.environment
                // npm 装的多是 node 脚本；node 往往就在脚本旁边，比如 nvm 的目录。
                env["PATH"] = (executable as NSString).deletingLastPathComponent + ":" + augmentedPATH(env["PATH"])
                for (k, v) in extra { env[k] = v }
                process.environment = env

                let out = Pipe(), err = Pipe()
                process.standardOutput = out
                process.standardError = err
                let input = dialogue == nil ? nil : Pipe()
                process.standardInput = input ?? FileHandle.nullDevice
                // 程序提前退出后再写，默认会收到 SIGPIPE，整个应用跟着退出。
                if let input { _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) }

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: ProviderError.toolFailed(LocalizedMessage("error.tool.cannotStart", ["tool": executable, "reason": LocalizedMessage(error)])))
                    return
                }

                let lock = NSLock()
                var timedOut = false
                @Sendable func stop() {
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    }
                }
                let killer = DispatchWorkItem {
                    lock.lock(); timedOut = true; lock.unlock()
                    stop()
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)

                var stdout = Data(), stderr = Data()
                let readers = DispatchGroup()
                readers.enter()
                DispatchQueue.global().async {
                    if let dialogue, let input {
                        converse(dialogue, input: input.fileHandleForWriting, output: out.fileHandleForReading, into: &stdout) {
                            killer.cancel()
                            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if process.isRunning { stop() } }
                        }
                    }
                    stdout += out.fileHandleForReading.readDataToEndOfFile()
                    readers.leave()
                }
                readers.enter()
                DispatchQueue.global().async { stderr = err.fileHandleForReading.readDataToEndOfFile(); readers.leave() }

                process.waitUntilExit()
                killer.cancel()
                // 子进程的子进程可能还拿着管道，最多再等 3 秒。
                _ = readers.wait(timeout: .now() + 3)

                lock.lock(); let didTimeOut = timedOut; lock.unlock()
                if didTimeOut {
                    let name = (executable as NSString).lastPathComponent
                    continuation.resume(throwing: ProviderError.toolFailed(LocalizedMessage("error.tool.timeout", ["tool": name, "seconds": Int(timeout)])))
                    return
                }
                continuation.resume(returning: CLIResult(stdout: stdout, stderr: stderr, exitCode: process.terminationStatus))
            }
        }
    }

    /// 写不进去说明程序已经退出，原因在它的退出码和 stderr 里，由调用方看有没有回答来判断。
    private static func converse(_ dialogue: CLIDialogue, input: FileHandle, output: FileHandle, into stdout: inout Data, finished: () -> Void) {
        defer { try? input.close() }
        var index = 0
        try? input.write(contentsOf: dialogue.requests[index])
        while case let chunk = output.availableData, !chunk.isEmpty {
            stdout += chunk
            switch dialogue.progress(index, stdout) {
            case .waiting: continue
            case .next where index + 1 < dialogue.requests.count:
                index += 1
                try? input.write(contentsOf: dialogue.requests[index])
            case .next, .finished: return finished()
            }
        }
    }

    /// 从 Finder 启动的 App 拿不到 shell 里的 PATH，补上常见的安装目录。
    static func augmentedPATH(_ current: String?) -> String {
        let extra = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"].map(QuotaPaths.expand)
        var parts = (current ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        for p in extra where !parts.contains(p) { parts.append(p) }
        return parts.joined(separator: ":")
    }

    /// nvm 装的 node 每个版本一个目录，应用的 PATH 里没有。
    static func nvmCandidates(_ tool: String) -> [String] {
        let versions = QuotaPaths.expand("~/.nvm/versions/node")
        return ((try? FileManager.default.contentsOfDirectory(atPath: versions)) ?? []).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
            .map { "\(versions)/\($0)/bin/\(tool)" }
    }

    /// 自定义路径优先，然后按候选顺序，最后查 `PATH`，返回第一个可执行文件。
    static func findTool(custom: String?, candidates: [String], path: String? = ProcessInfo.processInfo.environment["PATH"]) -> String? {
        let names = Set(candidates.map { ($0 as NSString).lastPathComponent })
        let onPath = (path ?? "").split(separator: ":").flatMap { folder in names.map { "\(folder)/\($0)" } }
        let list = ([custom].compactMap { $0 }.filter { !$0.isEmpty }) + candidates + onPath
        return list.map(QuotaPaths.expand).first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

// MARK: - 只读地读取本机凭据

enum LocalCredentials {
    /// 文件不存在返回 nil。
    static func readFile(_ path: String) throws -> Data? {
        let full = QuotaPaths.expand(path)
        guard FileManager.default.fileExists(atPath: full) else { return nil }
        do {
            return try Data(contentsOf: URL(fileURLWithPath: full))
        } catch {
            throw ProviderError.notConfigured(LocalizedMessage("error.file.unreadable", ["path": path, "reason": LocalizedMessage(error)]))
        }
    }

    /// 通过 Apple 签名的 `/usr/bin/security` 读别的 App 建的钥匙串条目。
    /// 条目不存在返回 nil；用户在系统弹框里拒绝等其他失败会抛错。
    static func keychainPassword(service: String, account: String? = nil) async throws -> String? {
        var args = ["find-generic-password", "-s", service]
        if let account { args += ["-a", account] }
        args.append("-w")
        // 系统可能弹出“允许访问钥匙串”的对话框，给用户留足时间。
        let result = try await CLIRunner.run("/usr/bin/security", args, timeout: 120)
        if result.exitCode == 44 { return nil } // errSecItemNotFound
        guard result.exitCode == 0 else {
            throw ProviderError.notConfigured(LocalizedMessage("error.keychain.itemUnreadable", ["item": service, "code": Int(result.exitCode)]))
        }
        let text = result.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return decodeHexIfNeeded(text)
    }

    /// macOS 26 起，`security -w` 遇到含非 ASCII 字节（比如换行）的值会输出小写十六进制。
    static func decodeHexIfNeeded(_ text: String) -> String {
        guard text.count >= 2, text.count % 2 == 0,
              text.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return text }
        var bytes = [UInt8]()
        bytes.reserveCapacity(text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return text }
            bytes.append(byte)
            index = next
        }
        guard let decoded = String(bytes: bytes, encoding: .utf8) else { return text }
        return decoded
    }

    /// 只读打开 SQLite，取第一行第一列的文本。数据库不存在返回 nil。
    static func sqliteText(path: String, query: String, binding: String) throws -> String? {
        let full = QuotaPaths.expand(path)
        guard FileManager.default.fileExists(atPath: full) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(full, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            let reason: LocalizedMessage = db.map { .verbatim(String(cString: sqlite3_errmsg($0))) } ?? LocalizedMessage("error.unknown")
            sqlite3_close(db)
            throw ProviderError.notConfigured(LocalizedMessage("error.database.cannotOpen", ["path": path, "reason": reason]))
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            throw ProviderError.responseChanged(LocalizedMessage("error.database.queryFailed", ["reason": String(cString: sqlite3_errmsg(db))]))
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, binding, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    /// JWT 的 payload（不校验签名，只读字段）。
    static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

// MARK: - PulseBar 自己保存的密钥（用户填的 API key）

enum SecretStore {
    private static let service = QuotaPaths.dataName == "PulseBar" ? "com.local.pulsebar.quota" : "\(QuotaPaths.dataName).quota"

    static func save(_ secret: String, for id: UUID) throws { try save(secret, account: id.uuidString) }
    static func read(_ id: UUID) throws -> String? { try read(account: id.uuidString) }
    static func delete(_ id: UUID) { _ = remove(account: id.uuidString) }

    static func save(_ secret: String, account: String) throws {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // 有就改，没有才加：先删再加的话，加失败时原来的也没了。
        let value: [String: Any] = [
            kSecValueData as String: Data(secret.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(base as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(base.merging(value) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw ProviderError.notConfigured(LocalizedMessage("error.keychain.saveFailed", ["reason": reason(status)])) }
    }

    static func read(account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw ProviderError.notConfigured(LocalizedMessage("error.keychain.readFailed", ["reason": reason(status)])) }
        return String(decoding: data, as: UTF8.self)
    }

    static func delete(account: String) throws {
        let status = remove(account: account)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ProviderError.notConfigured(LocalizedMessage("error.keychain.deleteFailed", ["reason": reason(status)]))
        }
    }

    private static func remove(account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        return SecItemDelete(query as CFDictionary)
    }

    private static func reason(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
    }
}
