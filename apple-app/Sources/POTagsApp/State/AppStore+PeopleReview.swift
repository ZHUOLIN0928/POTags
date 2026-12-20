import Foundation
import POTagsCore

/// Apple Photos 同款人物自标注复核（「确认更多照片」）与误合并批量移出并更新原型权重
@MainActor
public extension AppStore {
    func openPersonConfirmMoreSheet(personId: String) {
        personReviewTargetId = personId
        showPersonReviewSheet = true
    }

    func fetchPersonReviewCandidates(personId: String) async -> (candidates: [FaceReviewCandidate], errorMessage: String?) {
        guard rpcConnected, let libId = effectiveDaemonLibraryId else {
            return ([], "本地引擎未连接")
        }
        guard let targetId = resolveDaemonPersonId(for: personId) else {
            return ([], "当前人物为本地识别聚类，暂不支持守护进程复核")
        }
        do {
            let res = try await rpcBackend.peopleReviewCandidates(
                PeopleReviewCandidatesParams(libraryId: libId, personId: targetId, limit: 30)
            )
            return (res.candidates, nil)
        } catch {
            return ([], error.localizedDescription)
        }
    }

    func submitPersonReviewDecision(
        personId: String,
        candidate: FaceReviewCandidate,
        confirm: Bool
    ) async -> Bool {
        guard rpcConnected, let libId = effectiveDaemonLibraryId else {
            return false
        }
        guard let targetId = resolveDaemonPersonId(for: personId) else {
            showToast("当前人物暂不支持提交守护进程标注", isError: true)
            return false
        }
        let decision = confirm ? "confirm" : "reject"
        do {
            let res = try await rpcBackend.peopleReviewDecision(
                PeopleReviewDecisionParams(
                    libraryId: libId,
                    personId: targetId,
                    assetId: candidate.assetId,
                    faceOrdinal: candidate.faceOrdinal,
                    decision: decision
                )
            )
            if confirm {
                await refreshAlbumsAndRoots()
                await refreshAssets()
                if res.prototypeUpdated {
                    showToast("已归入人物并同步更新模型特征（\(res.updatedSampleCount) 样本）")
                }
            } else if res.prototypeUpdated {
                let negCount = res.negativeCount ?? 1
                showToast("已标记为不同人物并更新负样本排斥权重（\(negCount) 负样本）")
            }
            return true
        } catch {
            showToast("提交标注失败：\(error.localizedDescription)", isError: true)
            return false
        }
    }

    func batchRemoveAssetsFromPerson(_ assetIds: [String], personId: String) async {
        await performBatchUnassignFromPerson(assetIds, personId: personId)
    }

    private func resolveDaemonPersonId(for localPersonId: String) -> String? {
        guard localPersonId.hasPrefix("person-") else { return nil }
        return localPersonId
    }
}
