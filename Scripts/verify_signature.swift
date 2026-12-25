// verify_signature.swift <公钥> <签名> <文件>：更新签名和应用里的公钥对得上才返回 0。
import CryptoKit
import Foundation

let arguments = CommandLine.arguments
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: arguments[1])!)
guard key.isValidSignature(Data(base64Encoded: arguments[2])!, for: try Data(contentsOf: URL(filePath: arguments[3]))) else {
    FileHandle.standardError.write(Data("error: the private key does not match the public key in the app\n".utf8))
    exit(1)
}
