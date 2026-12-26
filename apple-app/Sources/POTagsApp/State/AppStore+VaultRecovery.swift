import Foundation
import POTagsCore

public struct VaultRecoveryActionError: Error, LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) { self.message = message }
}

/// 私密保险箱恢复密钥 RPC 动作（生成、轮换、使用恢复密钥重置口令并自动解锁）
@MainActor
public extension AppStore {
    func generateVaultRecoveryKey() async -> Result<VaultRecoveryKeyIssued, VaultRecoveryActionError> {
        guard let libId = effectiveVaultLibraryId else {
            return .failure(VaultRecoveryActionError("需连接本地加密服务后方可生成恢复密钥"))
        }
        vaultState.isBusy = true
        defer { vaultState.isBusy = false }

        do {
            let issued = try await rpcBackend.vaultGenerateRecoveryKey(VaultRecoveryKeyParams(libraryId: libId))
            await refreshVaultStatus()
            return .success(issued)
        } catch {
            return .failure(VaultRecoveryActionError(friendlyVaultRecoveryError(error)))
        }
    }

    func rotateVaultRecoveryKey() async -> Result<VaultRecoveryKeyIssued, VaultRecoveryActionError> {
        guard let libId = effectiveVaultLibraryId else {
            return .failure(VaultRecoveryActionError("需连接本地加密服务后方可轮换恢复密钥"))
        }
        vaultState.isBusy = true
        defer { vaultState.isBusy = false }

        do {
            let issued = try await rpcBackend.vaultRotateRecoveryKey(VaultRecoveryKeyParams(libraryId: libId))
            await refreshVaultStatus()
            return .success(issued)
        } catch {
            return .failure(VaultRecoveryActionError(friendlyVaultRecoveryError(error)))
        }
    }

    @discardableResult
    func recoverVaultPassphrase(recoveryKey: String, newPassphrase: String) async -> (Bool, String) {
        let keyTrimmed = recoveryKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let passTrimmed = newPassphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyTrimmed.isEmpty else {
            let msg = "请输入恢复密钥"
            vaultState.triggerAuthErrorShake(msg)
            return (false, msg)
        }
        guard passTrimmed.count >= 4 else {
            let msg = "新口令至少需要 4 个字符"
            vaultState.triggerAuthErrorShake(msg)
            return (false, msg)
        }
        guard let libId = effectiveVaultLibraryId else {
            let msg = "需连接本地加密服务后方可使用恢复密钥"
            vaultState.triggerAuthErrorShake(msg)
            return (false, msg)
        }

        vaultState.isBusy = true
        vaultState.errorMessage = nil
        defer { vaultState.isBusy = false }

        do {
            _ = try await rpcBackend.vaultRecoverPassphrase(
                VaultRecoverPassphraseParams(
                    libraryId: libId,
                    recoveryKey: keyTrimmed,
                    newPassphrase: passTrimmed
                )
            )
            await refreshVaultStatus()
            await refreshVaultItems()
            armVaultAutoLockTimer()
            showSuccessToast("口令已重置并解锁私密保险箱")
            await flushPendingVaultMoveIfNeeded()
            return (true, "口令已重置并解锁")
        } catch {
            let msg = friendlyVaultRecoveryError(error)
            vaultState.triggerAuthErrorShake(msg)
            return (false, msg)
        }
    }

    private func friendlyVaultRecoveryError(_ error: Error) -> String {
        if case POTagsBackendError.rpc(let code, _, let message) = error {
            switch code {
            case .cryptoAuthFailed:
                return "恢复密钥无效、已轮换或尝试过于频繁，请稍后再试"
            case .vaultLocked:
                return "私密保险箱已锁定，请先解锁后再管理恢复密钥"
            case .invalidParams:
                return "参数不合法（恢复密钥不可为空，新口令至少 4 位）"
            case .mergeConflict:
                return "恢复密钥状态已变更，请刷新后重试"
            default:
                return message
            }
        }
        return error.localizedDescription
    }
}
