import Foundation

// MARK: - Package C Private Vault RPC Method Names (Backward-Compatible Extension)

public enum VaultRPCMethodName: String, Sendable, CaseIterable {
    case status = "vault.status"
    case setup = "vault.setup"
    case unlock = "vault.unlock"
    case lock = "vault.lock"
    case changePassphrase = "vault.change_passphrase"
    case moveIn = "vault.move_in"
    case moveOut = "vault.move_out"
    case list = "vault.list"
    case preview = "vault.preview"
}

// MARK: - 1. vault.status

public struct VaultStatusParams: Codable, Sendable, Equatable {
    public let libraryId: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
    }

    public init(libraryId: String) {
        self.libraryId = libraryId
    }
}

public struct VaultStatusResult: Codable, Sendable, Equatable {
    public let libraryId: String
    public let configured: Bool
    public let locked: Bool
    public let touchIdSupported: Bool
    public let biometryType: String
    public let touchIdEnabled: Bool
    public let autoLockSecs: Int
    public let vaultedAssetCount: Int
    public let hasRecoveryKey: Bool?
    public let recoveryKeyFingerprint: String?
    public let recoveryKeyUpdatedAt: String?
    public let recoveryKeyVersion: Int?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case configured
        case locked
        case touchIdSupported = "touch_id_supported"
        case biometryType = "biometry_type"
        case touchIdEnabled = "touch_id_enabled"
        case autoLockSecs = "auto_lock_secs"
        case vaultedAssetCount = "vaulted_asset_count"
        case hasRecoveryKey = "has_recovery_key"
        case recoveryKeyFingerprint = "recovery_key_fingerprint"
        case recoveryKeyUpdatedAt = "recovery_key_updated_at"
        case recoveryKeyVersion = "recovery_key_version"
    }

    public init(
        libraryId: String = "",
        configured: Bool = false,
        locked: Bool = true,
        touchIdSupported: Bool = false,
        biometryType: String = "none",
        touchIdEnabled: Bool = false,
        autoLockSecs: Int = 600,
        vaultedAssetCount: Int = 0,
        hasRecoveryKey: Bool? = nil,
        recoveryKeyFingerprint: String? = nil,
        recoveryKeyUpdatedAt: String? = nil,
        recoveryKeyVersion: Int? = nil
    ) {
        self.libraryId = libraryId
        self.configured = configured
        self.locked = locked
        self.touchIdSupported = touchIdSupported
        self.biometryType = biometryType
        self.touchIdEnabled = touchIdEnabled
        self.autoLockSecs = autoLockSecs
        self.vaultedAssetCount = vaultedAssetCount
        self.hasRecoveryKey = hasRecoveryKey
        self.recoveryKeyFingerprint = recoveryKeyFingerprint
        self.recoveryKeyUpdatedAt = recoveryKeyUpdatedAt
        self.recoveryKeyVersion = recoveryKeyVersion
    }
}

// MARK: - 2. vault.setup

public struct VaultSetupParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let passphrase: String
    public let enableTouchId: Bool?
    public let biometricSecret: String?
    public let autoLockSecs: Int?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case passphrase
        case enableTouchId = "enable_touch_id"
        case biometricSecret = "biometric_secret"
        case autoLockSecs = "auto_lock_secs"
    }

    public init(
        libraryId: String,
        passphrase: String,
        enableTouchId: Bool? = nil,
        biometricSecret: String? = nil,
        autoLockSecs: Int? = nil
    ) {
        self.libraryId = libraryId
        self.passphrase = passphrase
        self.enableTouchId = enableTouchId
        self.biometricSecret = biometricSecret
        self.autoLockSecs = autoLockSecs
    }
}

public struct VaultSetupResult: Codable, Sendable, Equatable {
    public let configured: Bool
    public let locked: Bool
    public let touchIdEnabled: Bool

    enum CodingKeys: String, CodingKey {
        case configured
        case locked
        case touchIdEnabled = "touch_id_enabled"
    }

    public init(configured: Bool, locked: Bool, touchIdEnabled: Bool) {
        self.configured = configured
        self.locked = locked
        self.touchIdEnabled = touchIdEnabled
    }
}

// MARK: - 3. vault.unlock

public struct VaultUnlockParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let passphrase: String?
    public let biometricSecret: String?
    public let useSystemBiometric: Bool?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case passphrase
        case biometricSecret = "biometric_secret"
        case useSystemBiometric = "use_system_biometric"
    }

    public init(
        libraryId: String,
        passphrase: String? = nil,
        biometricSecret: String? = nil,
        useSystemBiometric: Bool? = nil
    ) {
        self.libraryId = libraryId
        self.passphrase = passphrase
        self.biometricSecret = biometricSecret
        self.useSystemBiometric = useSystemBiometric
    }
}

public struct VaultUnlockResult: Codable, Sendable, Equatable {
    public let locked: Bool
    public let autoLockSecs: Int

    enum CodingKeys: String, CodingKey {
        case locked
        case autoLockSecs = "auto_lock_secs"
    }

    public init(locked: Bool, autoLockSecs: Int) {
        self.locked = locked
        self.autoLockSecs = autoLockSecs
    }
}

// MARK: - 4. vault.lock

public struct VaultLockParams: Codable, Sendable, Equatable {
    public let libraryId: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
    }

    public init(libraryId: String) {
        self.libraryId = libraryId
    }
}

public struct VaultLockResult: Codable, Sendable, Equatable {
    public let locked: Bool
    public let wasUnlocked: Bool

    enum CodingKeys: String, CodingKey {
        case locked
        case wasUnlocked = "was_unlocked"
    }

    public init(locked: Bool, wasUnlocked: Bool) {
        self.locked = locked
        self.wasUnlocked = wasUnlocked
    }
}

// MARK: - 5. vault.change_passphrase

public struct VaultChangePassphraseParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let oldPassphrase: String
    public let newPassphrase: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case oldPassphrase = "old_passphrase"
        case newPassphrase = "new_passphrase"
    }

    public init(libraryId: String, oldPassphrase: String, newPassphrase: String) {
        self.libraryId = libraryId
        self.oldPassphrase = oldPassphrase
        self.newPassphrase = newPassphrase
    }
}

public struct VaultChangePassphraseResult: Codable, Sendable, Equatable {
    public let updated: Bool

    public init(updated: Bool) {
        self.updated = updated
    }
}

// MARK: - 6 & 7. vault.move_in / vault.move_out

public struct VaultMoveParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let assetIds: [String]

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case assetIds = "asset_ids"
    }

    public init(libraryId: String, assetIds: [String]) {
        self.libraryId = libraryId
        self.assetIds = assetIds
    }
}

public struct VaultMoveInResult: Codable, Sendable, Equatable {
    public let movedIn: Int

    enum CodingKeys: String, CodingKey {
        case movedIn = "moved_in"
    }

    public init(movedIn: Int) {
        self.movedIn = movedIn
    }
}

public struct VaultMoveOutResult: Codable, Sendable, Equatable {
    public let movedOut: Int

    enum CodingKeys: String, CodingKey {
        case movedOut = "moved_out"
    }

    public init(movedOut: Int) {
        self.movedOut = movedOut
    }
}

// MARK: - 8. vault.list

public struct VaultListParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let limit: Int?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case limit
    }

    public init(libraryId: String, limit: Int? = 200) {
        self.libraryId = libraryId
        self.limit = limit
    }
}

public struct VaultListResult: Codable, Sendable, Equatable {
    public let items: [AssetSummary]
    public let totalCount: Int

    enum CodingKeys: String, CodingKey {
        case items
        case totalCount = "total_count"
    }

    public init(items: [AssetSummary], totalCount: Int) {
        self.items = items
        self.totalCount = totalCount
    }
}

// MARK: - 9. vault.preview

public struct VaultPreviewParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let assetId: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case assetId = "asset_id"
    }

    public init(libraryId: String, assetId: String) {
        self.libraryId = libraryId
        self.assetId = assetId
    }
}

public struct VaultPreviewResult: Codable, Sendable, Equatable {
    public let assetId: String
    public let previewPath: String

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id"
        case previewPath = "preview_path"
    }

    public init(assetId: String, previewPath: String) {
        self.assetId = assetId
        self.previewPath = previewPath
    }
}
