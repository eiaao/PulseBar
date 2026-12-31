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
        #expect(try boundary.render(.text, interactive: true) == "claude-1 left 5h=0% reset=1s 5h-2=100% age=20m0s")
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

    @Test(arguments: ["current", "mixed", "legacy", "edges", "clarity"])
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
