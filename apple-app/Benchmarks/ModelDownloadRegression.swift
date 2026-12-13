// Run on macOS from apple-app (no network, no App launch):
// swiftc -swift-version 6 Sources/POTagsApp/DesignSystem/Formatters.swift Sources/POTagsApp/State/{LocalModelInventory,ModelDownloadManager,PerformancePreferences}.swift Benchmarks/ModelDownloadRegression.swift -o /tmp/potags-model-check && /tmp/potags-model-check
import Foundation

/// Deliberately ignores cancellation until the test delivers a late failure.
private actor Transfers {
    typealias Report = ModelDownloadManager.ProgressReport
    private var reports: [Report] = []
    private var completions: [CheckedContinuation<Void, any Error>] = []

    func start(_ report: @escaping Report) async throws {
        try await withCheckedThrowingContinuation { continuation in
            reports.append(report)
            completions.append(continuation)
        }
    }

    func report(for index: Int) async -> Report {
        let limit = ContinuousClock.now + .seconds(5)
        while reports.count <= index {
            precondition(ContinuousClock.now < limit, "transfer didn't start")
            await Task.yield()
        }
        return reports[index]
    }

    func finish(_ index: Int, fail: Bool) {
        if fail {
            completions[index].resume(throwing: CocoaError(.fileReadCorruptFile))
        } else {
            completions[index].resume()
        }
    }
}

@main @MainActor
enum ModelDownloadRegression {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        setenv("POTAGS_MODEL_DIR", directory.path, 1)

        // A download, inventory refresh or retry must not silently re-enable
        // an older preference. Explicit changes must survive a new instance.
        let suite = "ModelPreferences." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = ["potags.pack.siglip2", "potags.pack.yolox", "potags.pack.faces", "potags.pack.nsfw"]
        for key in keys { defaults.set(false, forKey: key) }
        let prefs = PerformancePreferences(defaults: defaults)
        precondition(LocalModelPackID.allCases.allSatisfy { !prefs.isPackEnabled($0) })

        let transfers = Transfers()
        let manager = ModelDownloadManager { _, _, report in try await transfers.start(report) }
        let path = directory.path
        _ = await manager.refreshInventory(modelDir: path)
        precondition(!manager.isReady(.yolox))
        manager.downloadPack(.yolox, to: path) { preconditionFailure("cancelled request completed") }
        let stale = await transfers.report(for: 0)
        manager.cancelDownload(.yolox)
        precondition(!manager.isAnyDownloading())

        var completed = false
        manager.downloadPack(.yolox, to: path) { completed = true }
        let current = await transfers.report(for: 1)
        stale(0.99, "late")
        await transfers.finish(0, fail: true)
        current(0.23, "new")
        let deadline = ContinuousClock.now + .seconds(5)
        while manager.state(for: .yolox) != .downloading(progress: 0.23, detail: "new") {
            precondition(ContinuousClock.now < deadline, "stale completion overwrote retry")
            await Task.yield()
        }

        // The inventory checks files, not the inference runtime. A local
        // marker exercises directory discovery without fetching any weights.
        try Data([1]).write(to: directory.appendingPathComponent(LocalModelInventory.yoloxFile))
        await transfers.finish(1, fail: false)
        while !completed {
            precondition(ContinuousClock.now < deadline, "retry didn't complete")
            await Task.yield()
        }
        precondition(manager.isReady(.yolox) && !manager.isAnyDownloading() && !manager.lastFeedbackIsError)
        precondition(keys.allSatisfy { defaults.object(forKey: $0) as? Bool == false })
        prefs.setPackEnabled(.faces, enabled: true)
        let reloaded = PerformancePreferences(defaults: defaults)
        precondition(LocalModelPackID.allCases.allSatisfy { reloaded.isPackEnabled($0) == ($0 == .faces) })
        print("OK: local inventory, cancel, retry, stale progress, stale failure, completion, preferences")
    }
}
