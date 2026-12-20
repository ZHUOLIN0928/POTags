#!/usr/bin/env swift
import Foundation
import CryptoKit

/// POTags v2 Ed25519 发布包签名与验签工具（零外部依赖，纯 Apple CryptoKit）
///
/// 用法:
///   swift scripts/sign-release.swift keygen <private-key-path>
///   swift scripts/sign-release.swift pubkey <private-key-path>
///   swift scripts/sign-release.swift sign <private-key-path> <file-path> <version>
///   swift scripts/sign-release.swift verify <pub-base64> <file-path> <version> <sha256-hex> <sig-base64>

enum CLIError: Error, CustomStringConvertible {
    case usage(String)
    case message(String)
    var description: String {
        switch self {
        case .usage(let text): return text
        case .message(let text): return text
        }
    }
}

func sha256HexAndSize(of url: URL) throws -> (String, Int64) {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    var total: Int64 = 0
    while true {
        let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
        if chunk.isEmpty { break }
        total += Int64(chunk.count)
        hasher.update(data: chunk)
    }
    let digest = hasher.finalize()
    let hex = digest.map { String(format: "%02x", $0) }.joined()
    return (hex, total)
}

func canonicalMessage(version: String, sha256: String, byteSize: Int64) -> Data {
    Data("POTAGS_RELEASE_V1|\(version)|\(sha256.lowercased())|\(byteSize)".utf8)
}

func loadPrivateKey(at path: String) throws -> Curve25519.Signing.PrivateKey {
    let raw = try String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let data = Data(base64Encoded: raw) else {
        throw CLIError.message("私钥文件不是有效的 Base64")
    }
    return try Curve25519.Signing.PrivateKey(rawRepresentation: data)
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let cmd = args.first else {
        throw CLIError.usage("用法: keygen | pubkey | sign | verify")
    }
    switch cmd {
    case "keygen":
        guard args.count == 2 else { throw CLIError.usage("用法: keygen <private-key-path>") }
        let path = args[1]
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let key: Curve25519.Signing.PrivateKey
        if FileManager.default.fileExists(atPath: path) {
            key = try loadPrivateKey(at: path)
        } else {
            key = Curve25519.Signing.PrivateKey()
            let encoded = key.rawRepresentation.base64EncodedString() + "\n"
            try encoded.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
        print(key.publicKey.rawRepresentation.base64EncodedString())

    case "pubkey":
        guard args.count == 2 else { throw CLIError.usage("用法: pubkey <private-key-path>") }
        let key = try loadPrivateKey(at: args[1])
        print(key.publicKey.rawRepresentation.base64EncodedString())

    case "sign":
        guard args.count == 4 else { throw CLIError.usage("用法: sign <private-key-path> <file-path> <version>") }
        let key = try loadPrivateKey(at: args[1])
        let fileURL = URL(fileURLWithPath: args[2])
        let version = args[3]
        let (sha256, byteSize) = try sha256HexAndSize(of: fileURL)
        let payload = canonicalMessage(version: version, sha256: sha256, byteSize: byteSize)
        let sig = try key.signature(for: payload)
        let out: [String: Any] = [
            "version": version,
            "sha256": sha256,
            "byte_size": byteSize,
            "ed25519_sig": sig.base64EncodedString(),
            "public_key": key.publicKey.rawRepresentation.base64EncodedString()
        ]
        let json = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: json, as: UTF8.self))

    case "verify":
        guard args.count == 6 else {
            throw CLIError.usage("用法: verify <pub-base64> <file-path> <version> <sha256-hex> <sig-base64>")
        }
        guard let pubData = Data(base64Encoded: args[1]),
              let sigData = Data(base64Encoded: args[5]) else {
            throw CLIError.message("公钥或签名不是有效 Base64")
        }
        let pubKey = try Curve25519.Signing.PublicKey(rawRepresentation: pubData)
        let (actualSha, actualSize) = try sha256HexAndSize(of: URL(fileURLWithPath: args[2]))
        guard actualSha.caseInsensitiveCompare(args[4]) == .orderedSame else {
            throw CLIError.message("SHA-256 校验失败: actual=\(actualSha) expected=\(args[4])")
        }
        let payload = canonicalMessage(version: args[3], sha256: actualSha, byteSize: actualSize)
        guard pubKey.isValidSignature(sigData, for: payload) else {
            throw CLIError.message("Ed25519 签名校验失败")
        }
        print("OK")

    default:
        throw CLIError.usage("未知子命令: \(cmd)")
    }
} catch {
    fputs("[sign-release] 错误: \(error)\n", stderr)
    exit(1)
}
