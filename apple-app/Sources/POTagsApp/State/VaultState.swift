import Foundation
import Security
import LocalAuthentication
import POTagsCore

/// 隔离的私密保险箱与敏感媒体保护状态子存储：
/// - 保险箱解锁/锁定、倒计时、临时预览解密路径与单图“小眼睛”揭示状态绝不污染主照片墙观察粒度；
/// - 内置 macOS Keychain（`kSecAccessControlBiometryCurrentSet`）与 `LocalAuthentication` Touch ID 双通道存取。
@MainActor
@Observable
public final class VaultState {
    public var status: VaultStatusResult = VaultStatusResult()
    public var items: [AssetSummary] = []
    public var gridItems: [AssetGridItem] = []
    public var previewPathsByAssetId: [String: String] = [:]
    public var selectedVaultAssetIds: Set<String> = []
    public var isVaultMultiSelectMode: Bool = false
    public var activeVaultLightboxAssetId: String?

    public var isBusy: Bool = false
    public var errorMessage: String?
    public var authShakeNonce: Int = 0

    /// 敏感内容保护（小眼睛 + 高斯模糊）会话级临时揭示集合（切页或锁库自动清零）
    public var revealedSensitiveAssetIds: Set<String> = []
    public var revealAllInPrivacyReview: Bool = false

    /// 移入保险箱时若保险箱未启用或已锁定，缓存待移入列表并在解锁后自动完成闭环
    public var showAuthSheetForMove: Bool = false
    public var pendingMoveAssetIds: [String] = []

    @ObservationIgnored private var autoLockTask: Task<Void, Never>?

    public init() {}

    public var isConfigured: Bool { status.configured }
    public var isLocked: Bool { status.locked }
    public var vaultedCount: Int { status.vaultedAssetCount }

    public func isSensitiveRevealed(_ assetId: String) -> Bool {
        revealAllInPrivacyReview || revealedSensitiveAssetIds.contains(assetId)
    }

    public func toggleSensitiveReveal(_ assetId: String) {
        if revealedSensitiveAssetIds.contains(assetId) {
            revealedSensitiveAssetIds.remove(assetId)
        } else {
            revealedSensitiveAssetIds.insert(assetId)
        }
    }

    public func clearSensitiveReveals() {
        revealedSensitiveAssetIds.removeAll()
        revealAllInPrivacyReview = false
    }

    public func triggerAuthErrorShake(_ message: String) {
        errorMessage = message
        authShakeNonce &+= 1
    }

    public func clearUnlockedData() {
        autoLockTask?.cancel()
        autoLockTask = nil
        items = []
        gridItems = []
        previewPathsByAssetId = [:]
        selectedVaultAssetIds = []
        isVaultMultiSelectMode = false
        activeVaultLightboxAssetId = nil
        revealedSensitiveAssetIds.removeAll()
        revealAllInPrivacyReview = false
    }

    public func scheduleAutoLock(seconds: Int, onExpire: @escaping @MainActor () async -> Void) {
        autoLockTask?.cancel()
        let clamped = max(30, seconds)
        autoLockTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(clamped))
            guard let self, !Task.isCancelled, !self.status.locked else { return }
            await onExpire()
        }
    }

    public func cancelAutoLockTimer() {
        autoLockTask?.cancel()
        autoLockTask = nil
    }
}

/// macOS 生物识别（Touch ID）探测与 `biometric_secret` Keychain 封装器
public enum VaultBiometricKeychain {
    private static let serviceName = "com.potags.v2.vault.biometric"
    private static let fallbackDefaultsPrefix = "potags.vault.biosecret.fallback."

    public static func probeBiometry() -> (supported: Bool, typeName: String) {
        let context = LAContext()
        var err: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else {
            return (false, "none")
        }
        switch context.biometryType {
        case .touchID:
            return (true, "touch_id")
        case .faceID:
            return (true, "face_id")
        case .opticID:
            return (true, "optic_id")
        default:
            return (false, "none")
        }
    }

    public static func generateRandomSecretHex() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// 优先存入受 `kSecAccessControlBiometryCurrentSet` 保护的 macOS Keychain；
    /// 若无签名 entitlement（开发期 CLI 构建返回 `-34018`），自动回退至受 `LAContext` 系统认证门控的存储。
    public static func storeSecret(_ secret: String, forLibrary libraryId: String) {
        guard let data = secret.data(using: .utf8) else { return }
        deleteSecret(forLibrary: libraryId)

        var accessError: Unmanaged<CFError>?
        if let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            .biometryCurrentSet,
            &accessError
        ) {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: libraryId,
                kSecAttrAccessControl as String: access,
                kSecValueData as String: data
            ]
            let status = SecItemAdd(query as CFDictionary, nil)
            if status == errSecSuccess {
                UserDefaults.standard.removeObject(forKey: fallbackDefaultsPrefix + libraryId)
                return
            }
        }
        // Fallback when running unsigned/ad-hoc local binary: always gated by live LAContext check before read
        UserDefaults.standard.set(secret, forKey: fallbackDefaultsPrefix + libraryId)
    }

    public static func deleteSecret(forLibrary libraryId: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: libraryId
        ]
        SecItemDelete(query as CFDictionary)
        UserDefaults.standard.removeObject(forKey: fallbackDefaultsPrefix + libraryId)
    }

    /// 触发系统 Touch ID 认证并取出 `biometric_secret`（异步不阻塞主线程）
    public static func retrieveSecretWithTouchID(
        forLibrary libraryId: String,
        reason: String = "解锁 POTags 私密保险箱"
    ) async -> (secret: String?, usedKeychainBiometry: Bool) {
        await Task.detached(priority: .userInitiated) {
            // 1. 优先尝试受硬件生物识别保护的 Keychain 条目
            let context = LAContext()
            context.localizedReason = reason
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: serviceName,
                kSecAttrAccount as String: libraryId,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecUseAuthenticationContext as String: context
            ]
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecSuccess, let data = item as? Data, let secret = String(data: data, encoding: .utf8) {
                return (secret, true)
            }

            // 2. 回退路径：强制经过真实 macOS LocalAuthentication Touch ID 校验后读取
            guard let fallback = UserDefaults.standard.string(forKey: fallbackDefaultsPrefix + libraryId),
                  !fallback.isEmpty else {
                return (nil, false)
            }
            let evalContext = LAContext()
            var authError: NSError?
            guard evalContext.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError) else {
                return (nil, false)
            }
            let verified: Bool = await withCheckedContinuation { continuation in
                evalContext.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { ok, _ in
                    continuation.resume(returning: ok)
                }
            }
            return verified ? (fallback, false) : (nil, false)
        }.value
    }
}
