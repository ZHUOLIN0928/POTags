import Foundation

/// Wave 3 任务包 G：Private Vault 恢复密钥 RPC 方法名
public enum VaultRecoveryRPCMethodName: String, Sendable, CaseIterable {
    case generateRecoveryKey = "vault.generate_recovery_key"
    case rotateRecoveryKey = "vault.rotate_recovery_key"
    case recoverPassphrase = "vault.recover_passphrase"
}

public struct VaultRecoveryKeyParams: Codable, Sendable, Equatable {
    public let libraryId: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
    }

    public init(libraryId: String) {
        self.libraryId = libraryId
    }
}

public struct VaultRecoveryKeyIssued: Codable, Sendable, Equatable, CustomDebugStringConvertible {
    public let libraryId: String
    /// 明文恢复密钥（仅签发响应返回一次，禁止落盘或写入调试日志）
    public let recoveryKey: String
    public let fingerprint: String
    public let updatedAt: String
    public let keyVersion: Int
    public let rotated: Bool

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case recoveryKey = "recovery_key"
        case fingerprint
        case updatedAt = "updated_at"
        case keyVersion = "key_version"
        case rotated
    }

    public init(
        libraryId: String,
        recoveryKey: String,
        fingerprint: String,
        updatedAt: String,
        keyVersion: Int,
        rotated: Bool
    ) {
        self.libraryId = libraryId
        self.recoveryKey = recoveryKey
        self.fingerprint = fingerprint
        self.updatedAt = updatedAt
        self.keyVersion = keyVersion
        self.rotated = rotated
    }

    public var debugDescription: String {
        "VaultRecoveryKeyIssued(libraryId: \(libraryId), recoveryKey: [REDACTED], fingerprint: \(fingerprint), updatedAt: \(updatedAt), keyVersion: \(keyVersion), rotated: \(rotated))"
    }
}

public struct VaultRecoverPassphraseParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let recoveryKey: String
    public let newPassphrase: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case recoveryKey = "recovery_key"
        case newPassphrase = "new_passphrase"
    }

    public init(libraryId: String, recoveryKey: String, newPassphrase: String) {
        self.libraryId = libraryId
        self.recoveryKey = recoveryKey
        self.newPassphrase = newPassphrase
    }
}

public struct VaultRecoveryResult: Codable, Sendable, Equatable {
    public let libraryId: String
    public let recovered: Bool
    public let locked: Bool
    public let autoLockSecs: Int
    public let keyVersion: Int

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case recovered
        case locked
        case autoLockSecs = "auto_lock_secs"
        case keyVersion = "key_version"
    }

    public init(
        libraryId: String,
        recovered: Bool,
        locked: Bool,
        autoLockSecs: Int,
        keyVersion: Int
    ) {
        self.libraryId = libraryId
        self.recovered = recovered
        self.locked = locked
        self.autoLockSecs = autoLockSecs
        self.keyVersion = keyVersion
    }
}

public extension UnixSocketRPCBackend {
    func vaultGenerateRecoveryKey(_ params: VaultRecoveryKeyParams) async throws -> VaultRecoveryKeyIssued {
        try await callRaw(methodName: VaultRecoveryRPCMethodName.generateRecoveryKey.rawValue, params: params)
    }

    func vaultRotateRecoveryKey(_ params: VaultRecoveryKeyParams) async throws -> VaultRecoveryKeyIssued {
        try await callRaw(methodName: VaultRecoveryRPCMethodName.rotateRecoveryKey.rawValue, params: params)
    }

    func vaultRecoverPassphrase(_ params: VaultRecoverPassphraseParams) async throws -> VaultRecoveryResult {
        try await callRaw(methodName: VaultRecoveryRPCMethodName.recoverPassphrase.rawValue, params: params)
    }
}
