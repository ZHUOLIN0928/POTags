import Foundation
import POTagsCore

/// Apple Photos 同款人物自标注复核（「确认更多照片」）与误合并批量移出并更新原型权重
@MainActor
public extension AppStore {
    func openPersonConfirmMoreSheet(personId: String) {
        personReviewTargetId = personId
        showPersonReviewSheet = true
    }

    func fetchPersonReviewCandidates(personId: String) async -> [FaceReviewCandidate] {
        guard rpcConnected, let libId = daemonBridge.daemonLibraryId else {
            return []
        }
        let targetId = resolveDaemonPersonId(for: personId)
        do {
            let res = try await rpcBackend.peopleReviewCandidates(
                PeopleReviewCandidatesParams(libraryId: libId, personId: targetId, limit: 30)
            )
            return res.candidates
        } catch {
            return []
        }
    }

    func submitPersonReviewDecision(
        personId: String,
        candidate: FaceReviewCandidate,
        confirm: Bool
    ) async -> Bool {
        guard rpcConnected, let libId = daemonBridge.daemonLibraryId else {
            return false
        }
        let targetId = resolveDaemonPersonId(for: personId)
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
            }
            return true
        } catch {
            showToast("提交标注失败：\(error.localizedDescription)", isError: true)
            return false
        }
    }

    func batchRemoveAssetsFromPerson(_ assetIds: [String], personId: String) async {
        guard !assetIds.isEmpty else { return }
        let personName = people.first(where: { $0.personId == personId })?.name ?? "该人物"
        for aid in assetIds {
            await unassignAssetFromPerson(assetId: aid, personId: personId)
        }
        selectionState.exitMultiSelect()
        showToast("已将 \(assetIds.count) 项移出「\(personName)」并更新人物特征权重")
    }

    private func resolveDaemonPersonId(for localPersonId: String) -> String {
        if localPersonId.hasPrefix("person-") {
            return localPersonId
        }
        return localPersonId
    }
}
