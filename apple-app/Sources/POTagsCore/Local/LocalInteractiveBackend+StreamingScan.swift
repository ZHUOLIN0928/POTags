import Foundation

extension LocalInteractiveBackend {
    /// 渐进式流式扫盘批次注入：让客户端在首扫尚未结束时即刻进入图库边扫边看
    func ingestStreamingBatch(
        _ batch: [LocalMediaScanner.ScannedAsset],
        rootId: String,
        expectedLibraryId: String
    ) {
        guard expectedLibraryId == activeLibraryId, !batch.isEmpty else { return }
        let added = registerScanned(batch, rootId: rootId)
        if !added.isEmpty {
            assetOrder.append(contentsOf: added)
        }
    }

    nonisolated func makeStreamingBatchHandler(
        rootId: String,
        expectedLibraryId: String,
        onBatchReady: (@Sendable () -> Void)?
    ) -> (@Sendable ([LocalMediaScanner.ScannedAsset]) -> Void)? {
        guard let onBatchReady else { return nil }
        return { [weak self] batch in
            guard let self else { return }
            Task {
                await self.ingestStreamingBatch(batch, rootId: rootId, expectedLibraryId: expectedLibraryId)
                onBatchReady()
            }
        }
    }
}
