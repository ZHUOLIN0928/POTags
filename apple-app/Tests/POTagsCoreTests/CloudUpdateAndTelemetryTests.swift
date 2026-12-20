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
}
