import Foundation
import Testing
@testable import PulseBarCLI

struct QuotaCLITests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let fixtures = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/quota-cli")

    @Test func recognizedProviders() throws {
        let data = try Data(contentsOf: fixtures.appending(path: "providers.json"))
        let ids = try JSONDecoder().decode(Set<String>.self, from: data)
        #expect(Set(Service.allCases.filter { $0 != .other }.map(\.rawValue)) == ids)
    }

    @Test func clockAndMeasurementBoundaries() throws {
        func read(_ source: String, _ written: Int = 1_800_000_000) throws -> QuotaReport {
            let data = Data(#"{"version":1,"resultScoped":true,"writtenAt":\#(written),"sources":[{"name":"private","id":"private","partial":false,\#(source)}]}"#.utf8)
            return try QuotaReport(data: data, provider: nil, now: now)
        }
        let boundary = try read(#""provider":"claude","readAt":1799998800,"windows":[{"id":"5h","name":"private","remaining":0,"resetsAt":1800000001},{"id":"5h","name":"private","remaining":100}]"#)
        #expect(boundary.status == .ok)
        #expect(try boundary.render(.text, interactive: true) == "claude-1 left 5h=0% reset=1s 5h-2=100% age=20m0s machine=unknown")
        let future = try read(#""provider":"codex","readAt":1800000001,"windows":[{"id":"primary","name":"private","remaining":100}]"#)
        #expect(future.status == .unknown && future.subscriptions.first?.windows.first?.remainingPercent == nil)
        let stale = try read(#""provider":"codex","readAt":1799998799,"windows":[{"id":"primary","name":"private","remaining":100}]"#)
        #expect(stale.status == .stale && stale.subscriptions.first?.windows.first?.remainingPercent == nil)
        let mixed = try read(#""provider":"codex","readAt":1799999370,"windows":[{"id":"secondary","name":"private","remaining":53}],"localCredits":{"readAt":1799998700,"value":45.75}"#, 1799999400)
        let row = try #require(mixed.subscriptions.first)
        #expect(row.status == .partial && row.windows.first?.remainingPercent == 53)
        #expect(row.balances.first?.status == .stale && row.balances.first?.value == nil)
        let mimo = try read(#""provider":"mimo","readAt":1800000000,"windows":[{"id":"plan","name":"private","remaining":0,"measured":true},{"id":"plan","name":"private","remaining":0}]"#)
        #expect(mimo.subscriptions.first?.windows.map(\.remainingPercent) == [0, nil])
        let qoder = try read(#""provider":"qoder","readAt":1800000000,"windows":[],"balances":[{"kind":"included","value":1,"unit":"credits"}]"#)
        #expect(qoder.status == .unknown && qoder.subscriptions.first?.balances.first?.value == nil)
    }

    @Test func defaultViewNamesTheMachineOfEachReading() throws {
        let data = try Data(contentsOf: fixtures.appending(path: "machines.status.json"))
        let human = try QuotaReport(data: data, provider: nil, now: now).render(.human, interactive: false)
        #expect(human.contains("Codex #1  10.25 credits  read 38s ago  on this machine"))
        #expect(human.contains("Claude #1  read 1m35s ago  on windows-fea1e8"))
        #expect(human.contains("Codex #2  45.75 credits  (3m0s ago on this machine)  windows read 30s ago\n  on windows-fea1e8"))
        #expect(human.contains("Claude #2  ERROR auth  read 38s ago  on mac-7c2e1f"))
        // A device name or other free text must not pass for an ID.
        let named = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "windows-fea1e8", with: "private-laptop")
        #expect(throws: CLIError.invalid) { try QuotaReport(data: Data(named.utf8), provider: nil, now: now) }
    }

    @Test func defaultViewShowsAliases() throws {
        let data = try Data(contentsOf: fixtures.appending(path: "aliases.status.json"))
        let human = try QuotaReport(data: data, provider: nil, now: now).render(.human, interactive: false)
        #expect(human.contains("read 38s ago  on mf (this machine)"))
        #expect(human.contains("read 1m35s ago  on 书房 \"PC\" (windows-fea1e8)"))
        #expect(human.contains("45.75 credits  (3m0s ago on mf)  windows read 30s ago\n  on 书房 \"PC\" (windows-fea1e8)"))
        #expect(human.contains("read 38s ago  on mac-7c2e1f\n")) // No alias, same as before.
    }

    @Test(arguments: [#"a\nb"#, #"\u001b[31m"#, #"a\u2028b"#, #"\u202eab"#, "", String(repeating: "a", count: 33)])
    func rejectsUnsafeAlias(_ alias: String) throws {
        let fixture = try String(contentsOf: fixtures.appending(path: "aliases.status.json"), encoding: .utf8)
        let data = Data(fixture.replacingOccurrences(of: #""alias": "mf""#, with: #""alias": "\#(alias)""#).utf8)
        #expect(throws: CLIError.invalid) { try QuotaReport(data: data, provider: nil, now: now) }
    }

    @Test(arguments: ["current", "mixed", "legacy", "edges", "clarity", "machines", "aliases"])
    func shared(_ name: String) throws {
        func load(_ suffix: String) throws -> Data { try Data(contentsOf: fixtures.appending(path: "\(name).\(suffix)")) }
        let report = try QuotaReport(data: load("status.json"), provider: nil, now: now)
        let text = try report.render(.text, interactive: true) + "\n"
        #expect(text == String(decoding: try load("txt"), as: UTF8.self))
        let json = try report.render(.json, interactive: true)
        let actual = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
        let expected = try #require(JSONSerialization.jsonObject(with: load("json")) as? NSDictionary)
        #expect(actual == expected)
        let human = try report.render(.human, interactive: false)
        for row in report.subscriptions {
            let number = try #require(row.id.split(separator: "-").last)
            let heading = "\(row.provider.name) #\(number)"
            let state = row.error.map { "ERROR \($0)" } ?? row.status.rawValue
            #expect(human.contains(row.status == .ok ? heading : heading + "  " + state))
        }
        for output in [text, human, json] {
            #expect(!output.contains("\u{1B}") && !output.contains("private"))
        }
    }
}
