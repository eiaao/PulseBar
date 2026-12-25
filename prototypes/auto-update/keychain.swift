// 两份不同的 ad-hoc 程序（模拟两个版本）：write 写入，check 由另一份来读、覆盖、删除重建。不弹窗：要授权的直接返回错误。
import Foundation
import Security
SecKeychainSetUserInteractionAllowed(false)
let service = "top.pulsebar.updatelab.keychain"
func q(_ a: String) -> [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: a] }
func add(_ a: String, _ v: String) -> OSStatus { SecItemAdd(q(a).merging([kSecValueData as String: Data(v.utf8)]) { $1 } as CFDictionary, nil) }
func read(_ a: String) -> (OSStatus, String?) {
    var out: CFTypeRef?
    let s = SecItemCopyMatching(q(a).merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &out)
    return (s, (out as? Data).map { String(decoding: $0.prefix(20), as: UTF8.self) })
}
if CommandLine.arguments[1] == "write" {
    print("old version adds:", add("a", "old"), add("b", "old"), "reads:", read("a"))
} else {
    print("new version reads a:", read("a"))
    print("overwrites a:", SecItemUpdate(q("a") as CFDictionary, [kSecValueData as String: Data("new".utf8)] as CFDictionary), "then reads:", read("a"))
    print("deletes b:", SecItemDelete(q("b") as CFDictionary), "adds again:", add("b", "new"), "then reads:", read("b"))
}
