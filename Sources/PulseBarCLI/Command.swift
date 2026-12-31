import Foundation

enum CLIError: Int32, Error {
    case usage = 2, unavailable, invalid, noMatch

    var message: String {
        switch self {
        case .usage: "invalid arguments; try pulsebar --help"
        case .unavailable: "status.json unavailable; enable Write status.json in Settings > About & Updates"
        case .invalid: "invalid or unsupported status.json"
        case .noMatch: "no matching subscriptions"
        }
    }
}

@main
enum Command {
    static let help = """
    Usage: pulsebar quota [provider] [--text | --json]
           pulsebar --help | --version
           pulsebar quota --help

    Read the optional status.json snapshot. No refresh or network access.
    Default: human-readable quota for all matching subscriptions.
    Agents: prefer --text to reduce token use (one English line per subscription).
    Programs: use --json for field-by-field parsing (schema v1, UTC).

    Examples:
      pulsebar quota
      pulsebar quota codex
      pulsebar quota claude --text
      pulsebar quota --json
      pulsebar quota codex --json
    """

    static let details = """

    Example with --text:
      codex-1 5h=86% left (reset in 4h32m) week=55% left (reset in 5d12h) age=38s

    age is time since the source was read. A missing reset time is unknown.
    ok       current values
    partial  some values usable, others missing or unavailable
    stale    older than 20 minutes, reset passed or expired
    unknown  no verifiable reading or legacy snapshot without result provenance
    error    last refresh failed
    Exit: 0 ok, 1 degraded report, 2 usage, 3 missing/disabled/unreadable,
          4 invalid/unsupported snapshot, 5 no match.
    """

    // Helpers/pulsebar lives alongside MacOS/PulseBar, including in rehearsal builds.
    private static var app: Bundle? {
        guard let binary = Bundle.main.executableURL else { return nil }
        let root = binary.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return root.pathExtension == "app" ? Bundle(url: root) : nil
    }

    private static func readSnapshot() throws -> Data {
        let directory: URL
        if let override = ProcessInfo.processInfo.environment["PULSEBAR_SUPPORT_DIR"], !override.isEmpty {
            directory = URL(filePath: override, directoryHint: .isDirectory)
        } else {
            let name = app?.object(forInfoDictionaryKey: "PulseBarDataName") as? String ?? "PulseBar"
            directory = URL.applicationSupportDirectory.appending(path: name)
        }
        // Do not follow a replacement link to another file or block on a pipe.
        let fd = open(directory.appending(path: "status.json").path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CLIError.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CLIError.unavailable }
        do { return try handle.readToEnd() ?? Data() }
        catch { throw CLIError.unavailable }
    }

    static func run(_ args: [String]) throws -> Int32 {
        if args == ["--version"] {
            let version = app?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            print("pulsebar \(version)")
            return 0
        }
        if args == ["--help"] || args == ["quota", "--help"] {
            print(help + (args.count == 2 ? "\n" + details : ""))
            return 0
        }
        guard args.first == "quota" else { throw CLIError.usage }
        var filter: String?
        var format = QuotaReport.Format.human
        for arg in args.dropFirst() {
            switch arg {
            case "--text", "--json":
                guard format == .human else { throw CLIError.usage }
                format = arg == "--text" ? .text : .json
            default:
                guard filter == nil, !arg.isEmpty, arg.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) }) else {
                    throw CLIError.usage
                }
                filter = arg
            }
        }
        let data = try readSnapshot()
        let report = try QuotaReport(data: data, provider: filter, now: Date(timeIntervalSince1970: Double(time(nil))))
        let interactive = isatty(STDOUT_FILENO) == 1 && getenv("NO_COLOR") == nil && ProcessInfo.processInfo.environment["TERM"] != "dumb"
        print(try report.render(format, interactive: interactive))
        return report.status == .ok ? 0 : 1
    }

    static func main() {
        do {
            exit(try run(Array(CommandLine.arguments.dropFirst())))
        } catch {
            let failure = error as? CLIError ?? .invalid
            FileHandle.standardError.write(Data("pulsebar: \(failure.message)\n".utf8))
            exit(failure.rawValue)
        }
    }
}
