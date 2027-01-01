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
    Default: remaining quota, credits and balances by anonymous subscription.
    Agents: prefer --text to reduce token use (one English line per subscription).
    Programs: use --json for field-by-field parsing (schema v1, UTC).

    Time fields
      age=38s          This subscription was last read successfully 38 seconds ago.
      reset=4h32m      This quota window resets in 4 hours 32 minutes.
      expires=2d0h     This plan or balance expires in 2 days.
      snapshot 5s ago  The status file was written 5 seconds ago.

    Machine fields
      machine=local           This reading came from the machine that wrote the file.
      machine=windows-7c2e1f  It came from that paired machine. IDs are anonymous
                              and stable. Match them to names in Settings > Devices.
      machine_alias=mac-mini  Optional alias set there. Quoted if it has spaces.

    Examples:
      pulsebar quota
      pulsebar quota codex
      pulsebar quota codex --text
      pulsebar quota claude --text
      pulsebar quota deepseek
      pulsebar quota --json
      pulsebar quota codex --json
    """

    static let details = """

    Example with --text:
      codex-1 left 5h=86% reset=4h32m week=55% reset=5d12h credits=10.25 age=38s machine=local
      deepseek-1 total=63.42 CNY topped_up=60 CNY granted=3.42 CNY age=38s machine=local
      claude-1 left 5h=91% reset=2h10m age=38s machine=windows-7c2e1f

    left means remaining quota. Missing times are unknown. No status means ok.
    DeepSeek totals already include the listed parts of the same currency.
    Codex credits use up to two decimals. Use --json for the exact amount.
    machine covers every value on the line, including errors, except credits with
    their own credits_age and credits_machine (read separately from the windows).
    The default view says "on this machine" or "on windows-7c2e1f", and with an
    alias "on mf (this machine)" or "on mac-mini (mac-9abb8e)".
    machine_alias and credits_machine_alias appear only for machines with an alias.
    Quoted aliases escape \" and \\. Aliases can change, so match on the ID.
    machine=unknown means the snapshot predates machine IDs.
    Missing amounts are not zero. Check individual items and partial reasons.
      partial=reset_credits  Reset credits unavailable, separate from reset times.
      partial=remote_amounts No usable local amount for the synced reading.
      unknown=remote_amounts No usable local amount and no quota windows.
      partial=amount_scope   Write status.json excludes amounts. To opt in,
                             turn it off and back on in Settings.
      partial=unspecified    No recognized reason in the snapshot.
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
        let tty = format == .human && isatty(STDOUT_FILENO) == 1
        let color = tty && getenv("NO_COLOR") == nil && ProcessInfo.processInfo.environment["TERM"] != "dumb"
        var size = winsize()
        let width = tty && ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0 && size.ws_col > 0 ? Int(size.ws_col) : 80
        print(try report.render(format, interactive: color, width: width))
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
