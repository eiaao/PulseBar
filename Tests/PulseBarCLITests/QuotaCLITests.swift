import Foundation
import Testing
@testable import PulseBarCLI

struct QuotaCLITests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let fixtures = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/quota-cli")

    @Test func recognizedProviders() throws {
        let data = try Data(contentsOf: fixtures.appending(path: "providers.json"))
        let ids = try JSONDecoder().decode(Set<String>.self, from: data)
        #expect(QuotaReport.providers == ids)
    }

    @Test func clockAndMeasurementBoundaries() throws {
        func read(_ source: String, _ written: Int = 1_800_000_000) throws -> QuotaReport {
            let data = Data(#"{"version":1,"resultScoped":true,"writtenAt":\#(written),"sources":[{"name":"private","id":"private","partial":false,\#(source)}]}"#.utf8)
            return try QuotaReport(data: data, provider: nil, now: now)
        }
        let boundary = try read(#""provider":"claude","readAt":1799998800,"windows":[{"id":"5h","name":"private","remaining":0,"resetsAt":1800000001},{"id":"5h","name":"private","remaining":100}]"#)
        #expect(boundary.status == .ok)
        #expect(try boundary.render(.text, interactive: true) == "claude-1 5h=0% left (reset in 1s) 5h-2=100% left age=20m0s")
        let future = try read(#""provider":"codex","readAt":1800000001,"windows":[{"id":"primary","name":"private","remaining":100}]"#)
        #expect(future.status == .unknown && future.subscriptions.first?.windows.first?.remainingPercent == nil)
        let stale = try read(#""provider":"codex","readAt":1799998799,"windows":[{"id":"primary","name":"private","remaining":100}]"#)
        #expect(stale.status == .stale && stale.subscriptions.first?.windows.first?.remainingPercent == nil)
        let mimo = try read(#""provider":"mimo","readAt":1800000000,"windows":[{"id":"plan","name":"private","remaining":0,"measured":true},{"id":"plan","name":"private","remaining":0}]"#)
        #expect(mimo.subscriptions.first?.windows.map(\.remainingPercent) == [0, nil])
        let qoder = try read(#""provider":"qoder","readAt":1800000000,"windows":[],"balances":[{"kind":"included","value":1,"unit":"credits"}]"#)
        #expect(qoder.status == .unknown && qoder.subscriptions.first?.balances.first?.value == nil)
    }

    @Test(arguments: ["current", "mixed", "legacy", "edges"])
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
            #expect(human.contains(row.id + "  " + row.status.rawValue))
        }
        for output in [text, human, json] {
            #expect(!output.contains("\u{1B}") && !output.contains("private"))
        }
    }
}
