import Compression
import CryptoKit
import Foundation

enum SyncError: LocalizedMessageError, Equatable {
    /// 开头不是 `PBS1`，或帧的长度、压缩内容不对。
    case malformed
    /// 解不开：多半是同步码不同。
    case undecryptable
    case closed
    case timeout
    /// 对方是 Windows，它连得进来，我们连过去却没有回应：多半是它的防火墙没放行。
    case firewall
    /// 对方回了 `{"error":…}`。
    case refused(String)
    /// 对方的协议版本不同。
    case version(Int)
    /// 内容不符合协议，附上是哪一项。
    case invalid(String)

    var message: LocalizedMessage {
        switch self {
        case .malformed: LocalizedMessage("error.sync.malformed")
        case .undecryptable: LocalizedMessage("error.sync.undecryptable")
        case .closed: LocalizedMessage("error.sync.closed")
        case .timeout: LocalizedMessage("error.sync.timeout")
        case .firewall: LocalizedMessage("error.sync.firewall")
        case let .refused(reason): reason == "removed" ? LocalizedMessage("error.sync.removed") : LocalizedMessage("error.sync.refused", ["reason": reason])
        case let .version(version): LocalizedMessage("error.sync.version", ["version": version])
        case let .invalid(what): LocalizedMessage("error.sync.invalid", ["what": what])
        }
    }
}

/// 一条连接的加解密，见协议第三节。两个方向各有密钥和计数器，顺序错了就解不开。
struct SyncCipher {
    static let magic = Data("PBS1".utf8)
    static let greetingLength = 36
    static let maxFrame = 16 << 20
    static let maxPlain = 64 << 20
    private static let tagLength = 16

    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    static func greeting() -> Data { magic + SymmetricKey(size: .bits256).bytes }

    /// `mine`、`theirs` 是握手时两边发出的 36 个字节。
    init(group: SyncGroup, mine: Data, theirs: Data, isClient: Bool) throws {
        guard theirs.count == Self.greetingLength, theirs.prefix(4) == Self.magic else { throw SyncError.malformed }
        let salt = isClient ? mine.dropFirst(4) + theirs.dropFirst(4) : theirs.dropFirst(4) + mine.dropFirst(4)
        let keys = HKDF<SHA256>.deriveKey(inputKeyMaterial: group.key, salt: Data(salt), info: Data("pulsebar-session-v1".utf8), outputByteCount: 64).bytes
        let client = SymmetricKey(data: keys.prefix(32)), server = SymmetricKey(data: keys.suffix(32))
        (sendKey, receiveKey) = isClient ? (client, server) : (server, client)
    }

    /// 压缩、加密成一帧，含开头 4 个字节的长度。
    mutating func seal(_ plain: Data) throws -> Data {
        let packed = try (plain as NSData).compressed(using: .zlib) as Data // 系统的 zlib 就是原始 DEFLATE
        guard packed.count + Self.tagLength <= Self.maxFrame, plain.count <= Self.maxPlain else { throw SyncError.malformed }
        let length = withUnsafeBytes(of: UInt32(packed.count + Self.tagLength).bigEndian) { Data($0) }
        let box = try AES.GCM.seal(packed, using: sendKey, nonce: Self.nonce(sent), authenticating: length)
        sent += 1
        return length + box.ciphertext + box.tag
    }

    /// 帧开头的长度，不含这 4 个字节自己。
    static func bodyLength(_ length: Data) throws -> Int {
        let count = Int(length.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard count >= tagLength, count <= maxFrame else { throw SyncError.malformed }
        return count
    }

    mutating func open(length: Data, body: Data) throws -> Data {
        let packed: Data
        do {
            let box = try AES.GCM.SealedBox(nonce: Self.nonce(received), ciphertext: body.dropLast(Self.tagLength), tag: body.suffix(Self.tagLength))
            packed = try AES.GCM.open(box, using: receiveKey, authenticating: length)
        } catch {
            throw SyncError.undecryptable
        }
        received += 1
        return try Self.inflate(packed)
    }

    /// 边解压边检查大小，免得很小的一帧撑满内存。
    private static func inflate(_ packed: Data) throws -> Data {
        var rest = packed[...], plain = Data()
        do {
            let filter = try InputFilter(.decompress, using: .zlib) { (count: Int) -> Data? in
                defer { rest = rest.dropFirst(count) }
                return rest.isEmpty ? nil : Data(rest.prefix(count))
            }
            while let chunk = try filter.readData(ofLength: 1 << 16), !chunk.isEmpty {
                plain.append(chunk)
                guard plain.count <= maxPlain else { throw SyncError.malformed }
            }
        } catch {
            throw SyncError.malformed
        }
        return plain
    }

    private static func nonce(_ counter: UInt64) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: Data(count: 4) + withUnsafeBytes(of: counter.bigEndian) { Data($0) })
    }
}
