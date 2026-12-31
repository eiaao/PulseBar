import Foundation
import Testing
@testable import PulseBar

struct CLIRegistrationTests {
    @Test func installReplaceAndRemove() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let app = home.appending(path: "Test App.app")
        let registration = CLIRegistration(home: home, app: app)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: home) }

        func bundle(_ version: String) throws {
            try manager.createDirectory(at: registration.tool.deletingLastPathComponent(), withIntermediateDirectories: true)
            try version.write(to: registration.tool, atomically: true, encoding: .utf8)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: registration.tool.path)
        }
        #expect(registration.state == .unavailable)
        try bundle("one")
        #expect(registration.state == .available)
        try registration.install()
        #expect(registration.state == .installed)
        #expect(try String(contentsOf: registration.link, encoding: .utf8) == "one")
        try manager.removeItem(at: app)
        try bundle("two")
        #expect(try String(contentsOf: registration.link, encoding: .utf8) == "two")
        try registration.remove()
        #expect(registration.state == .available)
        #expect(manager.isExecutableFile(atPath: registration.tool.path))

        // The link was replaced after the pane appeared. Neither action owns it.
        try "keep".write(to: registration.link, atomically: true, encoding: .utf8)
        #expect(registration.state == .conflict)
        #expect(throws: (any Error).self) { try registration.install() }
        #expect(throws: (any Error).self) { try registration.remove() }
        #expect(try String(contentsOf: registration.link, encoding: .utf8) == "keep")
        try manager.removeItem(at: registration.link)
        try manager.createSymbolicLink(atPath: registration.link.path, withDestinationPath: "missing")
        #expect(registration.state == .conflict)
        #expect(throws: (any Error).self) { try registration.install() }
        #expect(throws: (any Error).self) { try registration.remove() }
        #expect(try manager.destinationOfSymbolicLink(atPath: registration.link.path) == "missing")
        #expect(!manager.fileExists(atPath: home.appending(path: ".zshrc").path))
    }
}
