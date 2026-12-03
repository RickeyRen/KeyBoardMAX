// 增强固件更新清单的 Ed25519 签名工具（CryptoKit，不用装别的）。
//
//   swift tools/sign_manifest.swift generate <私钥文件>             生成新私钥（文件已存在就拒绝），打印公钥
//   swift tools/sign_manifest.swift pubkey   <私钥文件>             打印公钥（填进 RoyalKey/Firmware/FirmwareUpdates.swift 的 trustedKeys）
//   swift tools/sign_manifest.swift sign     <私钥文件> <清单> <签名输出>
//   swift tools/sign_manifest.swift verify   <公钥 base64> <清单> <签名>
//
// 私钥文件内容是 32 字节原始私钥的 base64，权限 600，绝不进仓库。签名文件内容是签名的 base64。
import CryptoKit
import Foundation

func fail(_ s: String) -> Never {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
    exit(1)
}

func loadKey(_ path: String) -> Curve25519.Signing.PrivateKey {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8),
          let raw = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else { fail("读不出私钥 \(path)") }
    return key
}

let a = CommandLine.arguments
guard a.count >= 3 else { fail("usage: sign_manifest.swift generate|pubkey|sign|verify …") }
switch a[1] {
case "generate":
    let path = a[2]
    guard !FileManager.default.fileExists(atPath: path) else { fail("\(path) 已经存在，不覆盖") }
    let key = Curve25519.Signing.PrivateKey()
    let dir = (path as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard FileManager.default.createFile(atPath: path, contents: (key.rawRepresentation.base64EncodedString() + "\n").data(using: .utf8),
                                         attributes: [.posixPermissions: 0o600]) else { fail("写不了 \(path)") }
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "pubkey":
    print(loadKey(a[2]).publicKey.rawRepresentation.base64EncodedString())
case "sign":
    guard a.count == 5 else { fail("usage: sign <私钥文件> <清单> <签名输出>") }
    let key = loadKey(a[2])
    guard let data = FileManager.default.contents(atPath: a[3]) else { fail("读不了 \(a[3])") }
    let sig = try key.signature(for: data)
    guard key.publicKey.isValidSignature(sig, for: data) else { fail("签完自检没通过") }
    try (sig.base64EncodedString() + "\n").write(toFile: a[4], atomically: true, encoding: .utf8)
case "verify":
    guard a.count == 5, let pub = Data(base64Encoded: a[2]), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pub),
          let data = FileManager.default.contents(atPath: a[3]),
          let sigText = try? String(contentsOfFile: a[4], encoding: .utf8),
          let sig = Data(base64Encoded: sigText.trimmingCharacters(in: .whitespacesAndNewlines)) else { fail("参数不对") }
    if key.isValidSignature(sig, for: data) { print("OK") } else { fail("签名不对") }
default:
    fail("未知命令 \(a[1])")
}
