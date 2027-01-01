import CryptoKit
import Foundation
import IOKit

/// 设备、账号、来源的标识，见 docs/sync-protocol.md 第一节。Windows 版要算出相同的结果。
enum SyncID {
    static func hash(_ lines: String...) -> String {
        SHA256.hash(data: Data(lines.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func device(hardware: String, user: String) -> String {
        String(hash("pulsebar-device-v1", hardware.lowercased(), user).prefix(32))
    }

    static func account(provider: String, site: String, account: String) -> String {
        hash("pulsebar-account-v1", provider, site, account)
    }

    /// 内置来源用固定的名字，其余哈希：本机的来源 ID 不外传。
    static func source(device: String, local: String) -> String {
        UsageSource.Kind(rawValue: local) != nil ? local : String(hash("pulsebar-source-v1", device, local).prefix(16))
    }

    /// 写进 status.json 的匿名机器标识。设备名里常有真名，设备 ID 用于同步，都不外传。每台电脑算出来都一样。
    static func machine(device: String, os: String) -> String {
        let kind = switch os {
        case "macos": "mac"
        case "windows": "windows"
        default: "device"
        }
        return "\(kind)-\(hash("pulsebar-machine-v1", device).prefix(6))"
    }

    /// 这台 Mac 上当前用户的设备 ID。
    static let thisDevice: String = {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(entry) }
        let uuid = IORegistryEntryCreateCFProperty(entry, "IOPlatformUUID" as CFString, nil, 0).takeRetainedValue() as! String // 每台 Mac 都有
        return device(hardware: uuid, user: String(getuid()))
    }()
}

/// 几台机器共用的同步码，同时是加密密钥的来源。
struct SyncCode: Equatable, Sendable {
    static let length = 16
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// 归一后的 16 个字符。
    let text: String

    static func generate() -> SyncCode {
        var random = SystemRandomNumberGenerator()
        return SyncCode(normalized: String((0..<length).map { _ in alphabet.randomElement(using: &random)! }))
    }

    /// 接受小写、空格、横线，以及容易看错的 O、I、L。不是一个完整的码时为 nil。
    init?(_ input: String) {
        let normalized = input.uppercased().filter { !$0.isWhitespace && $0 != "-" }
            .map { (character: Character) -> Character in character == "O" ? "0" : character == "I" || character == "L" ? "1" : character }
        guard normalized.count == Self.length, normalized.allSatisfy(Self.alphabet.contains) else { return nil }
        text = String(normalized)
    }

    private init(normalized: String) { text = normalized }

    /// 每 4 个一组，中间加横线。
    var display: String {
        stride(from: 0, to: Self.length, by: 4).map { String(text.dropFirst($0).prefix(4)) }.joined(separator: "-")
    }
}

/// 由同步码算出的组密钥。
struct SyncGroup: Equatable, Sendable {
    let key: SymmetricKey
    /// 广播里的组标签，只用来认出同组的机器，不能反推出同步码。
    let tag: String

    init(_ code: SyncCode) {
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(code.text.utf8)), salt: Data("pulsebar-sync-v1".utf8),
                                     info: Data("group".utf8), outputByteCount: 32)
        tag = String(SyncID.hash("pulsebar-group-v1", key.hex).prefix(16))
    }
}

extension SymmetricKey {
    var bytes: Data { withUnsafeBytes { Data($0) } }
    var hex: String { bytes.map { String(format: "%02x", $0) }.joined() }
}
