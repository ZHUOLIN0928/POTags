import CryptoKit
import Foundation
import Testing
@testable import POTagsCore

@Suite("Cloud Update & Telemetry")
struct CloudUpdateAndTelemetryTests {
    @Test("SemVer parsing and precedence")
    func semVerParsingAndOrdering() {
        let v210 = SemVer(string: "2.1.0")
        let vv210 = SemVer(string: "v2.1.0")
        let v220 = SemVer(string: "2.2.0")
        let v210Beta = SemVer(string: "2.1.0-beta.1")
        let v210Beta2 = SemVer(string: "2.1.0-beta.2")
        let v210Beta10 = SemVer(string: "2.1.0-beta.10")

        #expect(v210 != nil)
        #expect(v210 == vv210)
        #expect(v210! < v220!)
        #expect(v210Beta! < v210!)
        #expect(v210Beta! < v210Beta2!)
        #expect(v210Beta2! < v210Beta10!)
        #expect(SemVer(string: "invalid") == nil)
    }

    @Test("ReleaseSignatureVerifier validates file digest and Ed25519 signature")
    func signatureVerificationEndToEnd() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("potags-sig-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let archiveURL = tempDir.appendingPathComponent("POTags-2.2.0.zip")
        let payload = Data("POTAGS_TEST_ARCHIVE_PAYLOAD_V1".utf8)
        try payload.write(to: archiveURL)

        let digest = try ReleaseSignatureVerifier.sha256AndSize(for: archiveURL)
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKeyBase64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let canonical = CloudServiceConfig.canonicalReleaseMessage(
            version: "2.2.0",
            sha256: digest.sha256,
            byteSize: digest.byteSize
        )
        let signature = try privateKey.signature(for: Data(canonical.utf8)).base64EncodedString()

        let validRelease = ReleaseUpdateInfo(
            version: "2.2.0",
            downloadUrl: "https://example.com/POTags-2.2.0.zip",
            sha256: digest.sha256,
            byteSize: digest.byteSize,
            ed25519Sig: signature
        )

        // Valid signature passes.
        try ReleaseSignatureVerifier.verifyFile(at: archiveURL, against: validRelease, publicKeyBase64: publicKeyBase64)

        // Wrong version fails signature verification.
        let wrongVersion = ReleaseUpdateInfo(
            version: "2.2.1",
            downloadUrl: validRelease.downloadUrl,
            sha256: digest.sha256,
            byteSize: digest.byteSize,
            ed25519Sig: signature
        )
        #expect(throws: ReleaseSignatureError.self) {
            try ReleaseSignatureVerifier.verifyFile(at: archiveURL, against: wrongVersion, publicKeyBase64: publicKeyBase64)
        }

        // Wrong public key fails.
        let otherKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        #expect(throws: ReleaseSignatureError.self) {
            try ReleaseSignatureVerifier.verifyFile(at: archiveURL, against: validRelease, publicKeyBase64: otherKey)
        }

        // Modified byte fails integrity verification.
        var tampered = payload
        tampered[0] ^= 0xFF
        try tampered.write(to: archiveURL)
        #expect(throws: ReleaseSignatureError.self) {
            try ReleaseSignatureVerifier.verifyFile(at: archiveURL, against: validRelease, publicKeyBase64: publicKeyBase64)
        }
    }

    @Test("Announcement filtering respects version range, expiry, and dismissal")
    func announcementFiltering() {
        let now = ISO8601DateFormatter().date(from: "2026-12-20T00:00:00Z")!
        let notices = [
            RemoteAnnouncement(id: "ok-info", title: "Info", body: "Active", severity: "info", minVersion: "2.0.0", maxVersion: "2.5.0", expiresAt: "2027-01-01T00:00:00Z"),
            RemoteAnnouncement(id: "ok-crit", title: "Crit", body: "Urgent", severity: "critical", minVersion: "2.1.0"),
            RemoteAnnouncement(id: "too-new", title: "New", body: "Skip", minVersion: "2.3.0"),
            RemoteAnnouncement(id: "too-old", title: "Old", body: "Skip", maxVersion: "2.0.9"),
            RemoteAnnouncement(id: "expired", title: "Exp", body: "Skip", expiresAt: "2026-12-19T23:59:59Z"),
            RemoteAnnouncement(id: "dismissed", title: "Dis", body: "Skip")
        ]

        let visible = AppUpdateService.filterAnnouncements(
            notices,
            currentVersion: "2.1.0",
            dismissedIds: ["dismissed"],
            now: now
        )
        #expect(visible.map(\.id) == ["ok-crit", "ok-info"])
    }

    @Test("Telemetry payload strictly sanitizes PII and invalid error codes")
    func telemetrySanitization() {
        let suiteName = "potags.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let jobs = JobsStatusResult(
            globalPolicy: .idleOnly,
            overallProgress: 0.5,
            activeSummary: "/Users/alice/Pictures/secret.jpg",
            jobs: [
                BackgroundJob(
                    jobId: "job-1",
                    jobType: "ocr_extract",
                    title: "/Volumes/ZHUOLIN/private/IMG_001.jpg",
                    status: .running,
                    schedulePolicy: .idleOnly,
                    totalItems: 100,
                    processedItems: 42,
                    failedItems: 3,
                    currentItemLabel: "user@example.com /Users/alice/IMG_001.jpg",
                    updatedAt: "2026-12-20T00:00:00Z"
                )
            ]
        )

        let payload = TelemetryService.buildPayload(
            jobsStatus: jobs,
            totalOnlineAssets: 1234,
            eventType: "heartbeat",
            errorCodes: [
                "ocr_timeout": 2,
                "/Users/alice/bad.jpg": 5,
                "user@email.com": 1,
                "UPPERCASE_INVALID": 1,
                "zero_count": 0
            ],
            coremlCircuitTrips: 1,
            appVersion: "2.1.0",
            defaults: defaults,
            hardware: SanitizedHardwareProfile(osVersion: "26.2.0", arch: "arm64", chipTier: "Apple M4", ramGb: 16)
        )

        let json = payload.prettyJSONString()
        #expect(!json.contains("/Users/"))
        #expect(!json.contains("/Volumes/"))
        #expect(!json.contains(".jpg"))
        #expect(!json.contains("@"))
        #expect(payload.libraryBucket == "1k-10k")
        #expect(payload.pipelines.ocrDone == 42)
        #expect(payload.pipelines.ocrFailed == 3)
        #expect(payload.errorCodes == ["ocr_timeout": 2])
    }

    @Test("Beta channel enforces crash and performance telemetry while preserving feature opt-out")
    func betaChannelConsentEnforcement() {
        let userChoice = TelemetryConsentOptions(
            crashAndErrors: false,
            performanceAndAI: false,
            featureUsage: false
        )

        let stableEffective = userChoice.effective(for: .stable)
        #expect(!stableEffective.crashAndErrors)
        #expect(!stableEffective.performanceAndAI)
        #expect(!stableEffective.featureUsage)
        #expect(!stableEffective.isAnyEnabled)

        let betaEffective = userChoice.effective(for: .beta)
        #expect(betaEffective.crashAndErrors)
        #expect(betaEffective.performanceAndAI)
        #expect(!betaEffective.featureUsage)
        #expect(betaEffective.isAnyEnabled)

        let betaWithFeature = TelemetryConsentOptions(
            crashAndErrors: false,
            performanceAndAI: false,
            featureUsage: true
        ).effective(for: .beta)
        #expect(betaWithFeature.crashAndErrors)
        #expect(betaWithFeature.performanceAndAI)
        #expect(betaWithFeature.featureUsage)
    }

    @Test("Granular telemetry consent zeroes disabled sections and blocks empty send")
    func granularConsentZeroingAndBlocking() async {
        let suiteName = "potags.test.granular.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        TelemetryService.recordFeatureUse(.quickLookOpen, defaults: defaults)
        TelemetryService.recordFeatureUse(.quickLookOpen, defaults: defaults)
        TelemetryService.recordFeatureUse(.mapView, defaults: defaults)

        let jobs = JobsStatusResult(
            globalPolicy: .idleOnly,
            overallProgress: 1.0,
            activeSummary: "ok",
            jobs: [
                BackgroundJob(
                    jobId: "job-ocr",
                    jobType: "ocr_extract",
                    title: "OCR",
                    status: .completed,
                    schedulePolicy: .idleOnly,
                    totalItems: 10,
                    processedItems: 10,
                    failedItems: 1,
                    currentItemLabel: "",
                    updatedAt: "2026-12-20T00:00:00Z"
                )
            ]
        )

        // Disable performanceAndAI in stable: zeroes pipelines & totalAssets, keeps errors & features.
        let noPerf = TelemetryService.buildPayload(
            jobsStatus: jobs,
            totalOnlineAssets: 500,
            errorCodes: ["db_busy": 2],
            coremlCircuitTrips: 3,
            channel: .stable,
            consent: TelemetryConsentOptions(crashAndErrors: true, performanceAndAI: false, featureUsage: true),
            appVersion: "2.1.0",
            defaults: defaults,
            hardware: SanitizedHardwareProfile(osVersion: "26.2.0", arch: "arm64", chipTier: "Apple M4", ramGb: 16)
        )
        #expect(noPerf.totalAssets == 0)
        #expect(noPerf.libraryBucket == "hidden")
        #expect(noPerf.pipelines.ocrDone == 0)
        #expect(noPerf.pipelines.ocrFailed == 0)
        #expect(noPerf.errorCodes == ["db_busy": 2])
        #expect(noPerf.coremlCircuitTrips == 3)
        #expect(noPerf.featureCounts == ["quicklook_open": 2, "map_view": 1])

        // Disable crashAndErrors & featureUsage in beta: beta still forces crash + perf ON.
        let betaPayload = TelemetryService.buildPayload(
            jobsStatus: jobs,
            totalOnlineAssets: 500,
            errorCodes: ["db_busy": 2],
            coremlCircuitTrips: 3,
            channel: .beta,
            consent: .allDisabled,
            appVersion: "2.2.0-beta.1",
            defaults: defaults,
            hardware: SanitizedHardwareProfile(osVersion: "26.2.0", arch: "arm64", chipTier: "Apple M4", ramGb: 16)
        )
        #expect(betaPayload.channel == "beta")
        #expect(betaPayload.totalAssets == 500)
        #expect(betaPayload.pipelines.ocrDone == 10)
        #expect(betaPayload.errorCodes == ["db_busy": 2])
        #expect(betaPayload.coremlCircuitTrips == 3)
        #expect(betaPayload.featureCounts.isEmpty)

        // All disabled in stable sends zero network requests.
        let sendResult = await TelemetryService.sendIfDue(
            endpointURL: "https://127.0.0.1:1",
            enabled: true,
            channel: .stable,
            consent: .allDisabled,
            jobsStatus: jobs,
            totalOnlineAssets: 500,
            force: true,
            defaults: defaults
        )
        #expect(!sendResult.sent)
        #expect(sendResult.sentAt == nil)

        // FeatureUsageTracker clear removes stored counts.
        TelemetryService.clearFeatureCounts(defaults: defaults)
        #expect(TelemetryService.snapshotFeatureCounts(defaults: defaults).isEmpty)
    }

    @Test("Update availability respects stable vs beta channel")
    func updateChannelAvailability() {
        let betaRelease = ReleaseUpdateInfo(
            version: "2.2.0-beta.1",
            channel: "beta",
            downloadUrl: "https://example.com/POTags-2.2.0-beta.1.zip",
            sha256: "abc",
            byteSize: 100,
            ed25519Sig: "sig"
        )
        let prereleaseNoChannel = ReleaseUpdateInfo(
            version: "2.2.0-beta.2",
            downloadUrl: "https://example.com/POTags-2.2.0-beta.2.zip",
            sha256: "abc",
            byteSize: 100,
            ed25519Sig: "sig"
        )
        let stableRelease = ReleaseUpdateInfo(
            version: "2.2.0",
            channel: "stable",
            downloadUrl: "https://example.com/POTags-2.2.0.zip",
            sha256: "abc",
            byteSize: 100,
            ed25519Sig: "sig"
        )

        #expect(!AppUpdateService.isUpdateAvailable(betaRelease, currentVersion: "2.1.0", channel: .stable, osVersion: "26.0.0"))
        #expect(!AppUpdateService.isUpdateAvailable(prereleaseNoChannel, currentVersion: "2.1.0", channel: .stable, osVersion: "26.0.0"))
        #expect(AppUpdateService.isUpdateAvailable(stableRelease, currentVersion: "2.1.0", channel: .stable, osVersion: "26.0.0"))

        #expect(AppUpdateService.isUpdateAvailable(betaRelease, currentVersion: "2.1.0", channel: .beta, osVersion: "26.0.0"))
        #expect(AppUpdateService.isUpdateAvailable(prereleaseNoChannel, currentVersion: "2.1.0", channel: .beta, osVersion: "26.0.0"))
        #expect(AppUpdateService.isUpdateAvailable(stableRelease, currentVersion: "2.1.0", channel: .beta, osVersion: "26.0.0"))
    }

    @Test("ReleaseUpdateInfo and TelemetryReportPayload JSON round-trip preserves channel and feature counts")
    func codableRoundTrip() throws {
        let legacyReleaseJSON = Data("""
        {
            "version": "2.1.1",
            "download_url": "https://example.com/app.zip",
            "sha256": "deadbeef",
            "byte_size": 42,
            "ed25519_sig": "sig"
        }
        """.utf8)
        let decodedRelease = try JSONDecoder().decode(ReleaseUpdateInfo.self, from: legacyReleaseJSON)
        #expect(decodedRelease.channel == nil)
        #expect(decodedRelease.version == "2.1.1")

        let payload = TelemetryReportPayload(
            installId: "00000000-0000-0000-0000-000000000001",
            appVersion: "2.2.0-beta.1",
            channel: "beta",
            osVersion: "26.2.0",
            arch: "arm64",
            chipTier: "Apple M4",
            ramGb: 16,
            libraryBucket: "1-1k",
            eventType: "heartbeat",
            totalAssets: 120,
            pipelines: TelemetryPipelineCounts(ocrDone: 120),
            coremlCircuitTrips: 0,
            errorCodes: [:],
            featureCounts: ["quicklook_open": 5, "semantic_search": 3]
        )
        let encoded = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(TelemetryReportPayload.self, from: encoded)
        #expect(decoded.channel == "beta")
        #expect(decoded.featureCounts == ["quicklook_open": 5, "semantic_search": 3])
    }

    @Test("BackgroundJob decodes null/omitted current_item_label and cancelled status safely")
    func backgroundJobDecodingHandlesNullAndCancelled() throws {
        let nullLabelJSON = Data("""
        {
            "job_id": "job-null",
            "job_type": "ocr_extract",
            "title": "OCR",
            "status": "cancelled",
            "schedule_policy": "idle_only",
            "total_items": 10,
            "processed_items": 3,
            "failed_items": 0,
            "current_item_label": null,
            "updated_at": "2026-12-26T00:00:00Z"
        }
        """.utf8)
        let decodedNull = try JSONDecoder().decode(BackgroundJob.self, from: nullLabelJSON)
        #expect(decodedNull.currentItemLabel == "")
        #expect(decodedNull.status == .paused)

        let omittedLabelJSON = Data("""
        {
            "job_id": "job-omitted",
            "job_type": "semantic_embed",
            "title": "Embed",
            "status": "canceled",
            "schedule_policy": "auto",
            "total_items": 5,
            "processed_items": 1,
            "failed_items": 0,
            "updated_at": "2026-12-26T00:00:00Z"
        }
        """.utf8)
        let decodedOmitted = try JSONDecoder().decode(BackgroundJob.self, from: omittedLabelJSON)
        #expect(decodedOmitted.currentItemLabel == "")
        #expect(decodedOmitted.status == .paused)
    }

    @Test("Self-update script avoids global pkill and scopes daemon termination")
    func selfUpdateScriptScopingAndCleanup() {
        let withPID = AppUpdateService.buildSelfUpdateScript(
            pid: 1234,
            managedDaemonPID: 5678,
            stagedAppPath: "/tmp/stage/POTags.app",
            targetAppPath: "/Applications/POTags.app",
            backupAppPath: "/Applications/POTags.app.bak",
            archivePath: "/tmp/update.zip",
            stagingDirPath: "/tmp/stage",
            scriptDirPath: "/tmp/potags-update-abc"
        )
        #expect(!withPID.contains("pkill -TERM -x potagsd"))
        #expect(withPID.contains("MANAGED_DAEMON_PID=5678"))
        #expect(withPID.contains("kill -TERM \"$MANAGED_DAEMON_PID\""))
        #expect(withPID.contains("rm -rf \"$SCRIPT_DIR\""))

        let withoutPID = AppUpdateService.buildSelfUpdateScript(
            pid: 1234,
            managedDaemonPID: nil,
            stagedAppPath: "/tmp/stage/POTags.app",
            targetAppPath: "/Applications/POTags.app",
            backupAppPath: "/Applications/POTags.app.bak",
            archivePath: "/tmp/update.zip",
            stagingDirPath: "/tmp/stage",
            scriptDirPath: "/tmp/potags-update-def"
        )
        #expect(!withoutPID.contains("pkill -TERM -x potagsd"))
        #expect(withoutPID.contains("/usr/bin/pkill -TERM -f \"$TARGET_APP/Contents/Resources/potagsd\""))
    }

    @Test("GitHub fallback rejects unsigned releases and accepts valid signed metadata")
    func githubFallbackRejectsUnsignedReleases() async throws {
        final class StubProtocol: URLProtocol, @unchecked Sendable {
            private static let lock = NSLock()
            nonisolated(unsafe) static var responder: ((URLRequest) -> (Int, Data))?

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                let handler = Self.lock.withLock { Self.responder }
                let (code, body) = handler?(request) ?? (500, Data())
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: code,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}

            static func setResponder(_ fn: @escaping (URLRequest) -> (Int, Data)) {
                lock.withLock { responder = fn }
            }
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // 1. No POTags-release-meta.json asset -> unsigned release rejected (nil).
        StubProtocol.setResponder { req in
            if req.url?.path.contains("manifest.json") == true {
                return (503, Data())
            }
            let gh = """
            {"tag_name":"v2.2.0","assets":[{"name":"POTags-2.2.0.zip","size":100,"browser_download_url":"https://example.com/POTags-2.2.0.zip"}]}
            """
            return (200, Data(gh.utf8))
        }
        let noMeta = try await AppUpdateService.fetchManifest(endpointURL: "https://worker.invalid", session: session)
        #expect(noMeta.latestRelease == nil)

        // 2. POTags-release-meta.json with empty signature -> rejected (nil).
        StubProtocol.setResponder { req in
            if req.url?.path.contains("manifest.json") == true { return (503, Data()) }
            if req.url?.lastPathComponent == "POTags-release-meta.json" {
                let meta = """
                {"version":"2.2.0","download_url":"https://example.com/POTags-2.2.0.zip","sha256":"\(String(repeating: "a", count: 64))","byte_size":100,"ed25519_sig":""}
                """
                return (200, Data(meta.utf8))
            }
            let gh = """
            {"tag_name":"v2.2.0","assets":[{"name":"POTags-release-meta.json","size":200,"browser_download_url":"https://example.com/POTags-release-meta.json"}]}
            """
            return (200, Data(gh.utf8))
        }
        let emptySig = try await AppUpdateService.fetchManifest(endpointURL: "https://worker.invalid", session: session)
        #expect(emptySig.latestRelease == nil)

        // 3. POTags-release-meta.json with invalid sha256 (not 64 hex) -> rejected (nil).
        StubProtocol.setResponder { req in
            if req.url?.path.contains("manifest.json") == true { return (503, Data()) }
            if req.url?.lastPathComponent == "POTags-release-meta.json" {
                let meta = """
                {"version":"2.2.0","download_url":"https://example.com/POTags-2.2.0.zip","sha256":"not-hex","byte_size":100,"ed25519_sig":"validSigBase64=="}
                """
                return (200, Data(meta.utf8))
            }
            let gh = """
            {"tag_name":"v2.2.0","assets":[{"name":"POTags-release-meta.json","size":200,"browser_download_url":"https://example.com/POTags-release-meta.json"}]}
            """
            return (200, Data(gh.utf8))
        }
        let badSha = try await AppUpdateService.fetchManifest(endpointURL: "https://worker.invalid", session: session)
        #expect(badSha.latestRelease == nil)

        // 4. Valid 64-hex sha256 + non-empty signature -> accepted.
        let validHex = String(repeating: "0123456789abcdef", count: 4)
        StubProtocol.setResponder { req in
            if req.url?.path.contains("manifest.json") == true { return (503, Data()) }
            if req.url?.lastPathComponent == "POTags-release-meta.json" {
                let meta = """
                {"version":"2.2.0","download_url":"https://example.com/POTags-2.2.0.zip","sha256":"\(validHex)","byte_size":100,"ed25519_sig":"validSigBase64=="}
                """
                return (200, Data(meta.utf8))
            }
            let gh = """
            {"tag_name":"v2.2.0","assets":[{"name":"POTags-release-meta.json","size":200,"browser_download_url":"https://example.com/POTags-release-meta.json"}]}
            """
            return (200, Data(gh.utf8))
        }
        let valid = try await AppUpdateService.fetchManifest(endpointURL: "https://worker.invalid", session: session)
        #expect(valid.latestRelease?.version == "2.2.0")
        #expect(valid.latestRelease?.sha256 == validHex)
        #expect(valid.latestRelease?.ed25519Sig == "validSigBase64==")
    }
}
