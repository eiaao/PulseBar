import Foundation
import Testing
@testable import PulseBar

@MainActor
struct QuotaSecretTests {
    /// 每读一次钥匙串，系统可能就弹一次授权框。
    @Test func asksOncePerLaunch() throws {
        var reads = 0, isAllowed = false
        let store = QuotaStore(defaults: UserDefaults(suiteName: "pb-secret-\(UUID().uuidString)")!, directory: FileManager.default.temporaryDirectory.appending(path: "pb-secret-\(UUID().uuidString)")) { _ in
            reads += 1
            if !isAllowed { throw CocoaError(.userCancelled) }
            return "key"
        }
        let id = UUID()
        #expect(throws: CocoaError.self) { try store.secret(for: id, askAgain: false) }
        #expect(throws: CocoaError.self) { try store.secret(for: id, askAgain: false) }
        #expect(reads == 1)
        isAllowed = true
        #expect(try store.secret(for: id, askAgain: true) == "key")
        #expect(try store.secret(for: id, askAgain: true) == "key")
        #expect(try store.secret(for: id, askAgain: false) == "key")
        #expect(reads == 2)
    }
}
