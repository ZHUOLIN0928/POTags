import AppKit
import Darwin
import Foundation
import POTagsCore

@MainActor
public extension AppStore {
    func bootstrapCloudServicesIfNeeded() async {
        guard !cloudState.didBootstrapCloudServices else { return }
        cloudState.didBootstrapCloudServices = true

        do {
            try await Task.sleep(for: .seconds(3))
        } catch {
            return
        }
        guard !Task.isCancelled else { return }

        await checkForUpdatesNow(userInitiated: false)
        if preferences.effectiveTelemetryConsent.isAnyEnabled {
            await sendTelemetryHeartbeatNow(force: false)
        }
    }

    func checkForUpdatesNow(userInitiated: Bool) async {
        guard !cloudState.updatePhase.isBusy else { return }
        if userInitiated {
            cloudState.updatePhase = .checking
        }

        do {
            let manifest = try await AppUpdateService.fetchManifest(channel: preferences.updateChannel)
            cloudState.lastCheckedAt = Date()

            let dismissed = Set(preferences.dismissedAnnouncementIds)
            cloudState.activeAnnouncements = AppUpdateService.filterAnnouncements(
                manifest.announcements,
                currentVersion: CloudServiceConfig.currentAppVersion,
                dismissedIds: dismissed
            )

            // Always prefer the pinned embedded public key unless empty.
            if CloudServiceConfig.releasePublicKeyBase64.isEmpty,
               let remoteKey = manifest.releasePublicKey, !remoteKey.isEmpty {
                cloudState.manifestPublicKey = remoteKey
            } else {
                cloudState.manifestPublicKey = CloudServiceConfig.releasePublicKeyBase64
            }

            let allowUpdateCheck = userInitiated || preferences.enableAutoUpdateCheck
            guard allowUpdateCheck else { return }

            let skipped = userInitiated ? "" : preferences.skippedUpdateVersion
            if let release = manifest.latestRelease,
               AppUpdateService.isUpdateAvailable(
                   release,
                   currentVersion: CloudServiceConfig.currentAppVersion,
                   skippedVersion: skipped,
                   channel: preferences.updateChannel
               ) {
                cloudState.availableUpdate = release
                cloudState.updatePhase = .available
                if userInitiated {
                    cloudState.showUpdateSheet = true
                }
            } else {
                cloudState.availableUpdate = nil
                cloudState.updatePhase = .upToDate
                if userInitiated {
                    showToast("当前已是最新版本 v\(CloudServiceConfig.currentAppVersion)")
                }
            }
        } catch {
            if userInitiated {
                cloudState.updatePhase = .error("检查更新失败：\(error.localizedDescription)")
                showToast("检查更新失败，请检查网络连接", isError: true)
            }
        }
    }

    func downloadAndInstallAvailableUpdate() async {
        guard let release = cloudState.availableUpdate else { return }
        if case .readyToInstall = cloudState.updatePhase, let archiveURL = cloudState.verifiedArchiveURL {
            applyVerifiedUpdateArchive(archiveURL)
            return
        }
        guard !cloudState.updatePhase.isBusy else { return }

        guard cloudState.isUpdateSigned else {
            cloudState.updatePhase = .error(AppUpdateError.unsignedRelease.localizedDescription)
            return
        }

        cloudState.updatePhase = .downloading(0.0)
        do {
            let archiveURL = try await AppUpdateService.downloadAndVerifyUpdate(
                release,
                publicKeyBase64: cloudState.manifestPublicKey
            ) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if progress >= 1.0 {
                        self.cloudState.updatePhase = .verifying
                    } else {
                        self.cloudState.updatePhase = .downloading(progress)
                    }
                }
            }
            cloudState.verifiedArchiveURL = archiveURL
            cloudState.updatePhase = .readyToInstall
            applyVerifiedUpdateArchive(archiveURL)
        } catch {
            cloudState.verifiedArchiveURL = nil
            cloudState.updatePhase = .error(error.localizedDescription)
        }
    }

    private func applyVerifiedUpdateArchive(_ archiveURL: URL) {
        cloudState.updatePhase = .installing
        let managedPID = daemonProcess.managedPID
        do {
            try AppUpdateService.installVerifiedArchiveAndRelaunch(
                archiveURL: archiveURL,
                currentBundleURL: Bundle.main.bundleURL,
                managedDaemonPID: managedPID
            ) { [weak self] in
                self?.cloudState.showUpdateSheet = false
                self?.cancelBackgroundWorkersForShutdown()
                LibraryWindowRegistry.shared.terminateSecondaryDaemons()
                BackgroundResidencyController.shared.markExplicitQuitForSelfUpdate()
                Task { @MainActor [weak self] in
                    await self?.daemonProcess.terminateManagedDaemonAsync()
                    NSApp.terminate(nil)
                    try? await Task.sleep(for: .milliseconds(350))
                    Darwin.exit(0)
                }
            }
        } catch {
            cloudState.updatePhase = .error(error.localizedDescription)
        }
    }

    func skipAvailableUpdate() {
        guard let version = cloudState.availableUpdate?.version else { return }
        preferences.skippedUpdateVersion = version
        cloudState.showUpdateSheet = false
        cloudState.availableUpdate = nil
        cloudState.updatePhase = .idle
        showToast("已跳过版本 v\(version)")
    }

    func dismissAnnouncement(_ id: String) {
        if !preferences.dismissedAnnouncementIds.contains(id) {
            preferences.dismissedAnnouncementIds.append(id)
        }
        cloudState.activeAnnouncements.removeAll { $0.id == id }
    }

    func setUpdateChannel(_ channel: UpdateChannel) {
        guard preferences.updateChannel != channel else { return }
        preferences.updateChannel = channel
        refreshTelemetryPreviewJSON()

        if channel == .stable,
           let release = cloudState.availableUpdate,
           !AppUpdateService.isUpdateAvailable(
               release,
               currentVersion: CloudServiceConfig.currentAppVersion,
               skippedVersion: "",
               channel: .stable
           ) {
            cloudState.availableUpdate = nil
            cloudState.verifiedArchiveURL = nil
            cloudState.updatePhase = .idle
        }

        if channel == .beta {
            showToast("已加入测试版频道，正在检查可用测试版")
            Task { await checkForUpdatesNow(userInitiated: false) }
        } else {
            showToast("已切回正式版频道，恢复自定义诊断选项")
        }
    }

    func recordFeatureUsage(_ key: TelemetryFeatureKey) {
        guard preferences.effectiveTelemetryConsent.featureUsage else { return }
        TelemetryService.recordFeatureUse(key)
    }

    private func collectTelemetryErrorCodes() -> [String: Int] {
        var counts: [String: Int] = [:]
        for job in jobsState.status.jobs where job.failedItems > 0 {
            let safeType = job.jobType
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
            counts["\(safeType)_failed", default: 0] += job.failedItems
        }
        return TelemetryService.sanitizeErrorCodes(counts)
    }

    private func collectCoreMLCircuitTrips() -> Int {
        daemonBridge.coremlCircuitTrips
    }

    func refreshTelemetryPreviewJSON() {
        let payload = TelemetryService.buildPayload(
            jobsStatus: jobsState.status,
            totalOnlineAssets: max(totalLibraryAssetCount, cachedAllAssets.count),
            eventType: "heartbeat",
            errorCodes: collectTelemetryErrorCodes(),
            coremlCircuitTrips: collectCoreMLCircuitTrips(),
            channel: preferences.updateChannel,
            consent: preferences.effectiveTelemetryConsent
        )
        cloudState.anonymousInstallId = payload.installId
        cloudState.telemetryPreviewPayload = payload
        cloudState.telemetryPreviewJSON = payload.prettyJSONString()
    }

    func resetAnonymousTelemetryId() {
        let fresh = TelemetryService.resetInstallId()
        cloudState.anonymousInstallId = fresh
        cloudState.lastTelemetrySentAt = nil
        refreshTelemetryPreviewJSON()
        showToast("已生成新的匿名标识")
    }

    func sendTelemetryHeartbeatNow(force: Bool = false) async {
        let effective = preferences.effectiveTelemetryConsent
        let result = await TelemetryService.sendIfDue(
            enabled: effective.isAnyEnabled,
            channel: preferences.updateChannel,
            consent: effective,
            jobsStatus: jobsState.status,
            totalOnlineAssets: max(totalLibraryAssetCount, cachedAllAssets.count),
            eventType: "heartbeat",
            errorCodes: collectTelemetryErrorCodes(),
            coremlCircuitTrips: collectCoreMLCircuitTrips(),
            force: force
        )
        if let sentAt = result.sentAt {
            cloudState.lastTelemetrySentAt = sentAt
        }
    }

    func acknowledgeTelemetryNotice(keepEnabled: Bool) {
        if !keepEnabled {
            if preferences.updateChannel == .beta {
                preferences.telemetryFeatureUsage = false
                showToast("已关闭功能使用统计（测试版保留必需诊断）")
            } else {
                preferences.enableAnonymousTelemetry = false
                showToast("已关闭全部匿名诊断与统计")
            }
        }
        preferences.didAcknowledgeTelemetryNotice = true
        refreshTelemetryPreviewJSON()
    }
}
