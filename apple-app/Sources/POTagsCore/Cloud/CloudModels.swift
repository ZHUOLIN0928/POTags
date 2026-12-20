import CryptoKit
import Foundation

public enum CloudServiceConfig {
    public static let releasePublicKeyBase64 = "k7+GdKmIGH+zdrtwY2r8XlzqPEiJ293q4lJCU38inbY="
    public static let githubRepo = "ZHUOLIN0928/POTags"
    public static let fallbackEndpointURL = "https://potags-cloud.laizhuolin0928.workers.dev"

    public static var defaultEndpointURL: String {
        if let raw = ProcessInfo.processInfo.environment["POTAGS_CLOUD_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        }
        return fallbackEndpointURL
    }

    public static var currentAppVersion: String {
        let raw = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmed = raw.hasPrefix("v") || raw.hasPrefix("V") ? String(raw.dropFirst()) : raw
        return trimmed.isEmpty ? "2.1.0" : trimmed
    }

    public static func canonicalReleaseMessage(version: String, sha256: String, byteSize: Int64) -> String {
        let normalizedVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
        return "POTAGS_RELEASE_V1|\(normalizedVersion)|\(sha256.lowercased())|\(byteSize)"
    }
}

public struct SemVer: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [String]

    public init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    public init?(string raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        guard !s.isEmpty else { return nil }

        // Strip build metadata (+...)
        if let plusIdx = s.firstIndex(of: "+") {
            s = String(s[..<plusIdx])
        }

        let preSplit = s.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreParts = preSplit[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(coreParts.count),
              let maj = Int(coreParts[0]), maj >= 0,
              let min = Int(coreParts[1]), min >= 0 else {
            return nil
        }
        let pat: Int
        if coreParts.count == 3 {
            guard let parsed = Int(coreParts[2]), parsed >= 0 else { return nil }
            pat = parsed
        } else {
            pat = 0
        }

        var pre: [String] = []
        if preSplit.count == 2 {
            let ids = preSplit[1].split(separator: ".", omittingEmptySubsequences: false)
            guard !ids.isEmpty, ids.allSatisfy({ !$0.isEmpty }) else { return nil }
            pre = ids.map(String.init)
        }

        self.init(major: maj, minor: min, patch: pat, prerelease: pre)
    }

    public var description: String {
        let base = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? base : "\(base)-\(prerelease.joined(separator: "."))"
    }

    public static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
        case (true, true): return false
        case (false, true): return true
        case (true, false): return false
        case (false, false):
            let count = min(lhs.prerelease.count, rhs.prerelease.count)
            for idx in 0..<count {
                let a = lhs.prerelease[idx]
                let b = rhs.prerelease[idx]
                if a == b { continue }
                switch (Int(a), Int(b)) {
                case (let ai?, let bi?): return ai < bi
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return a < b
                }
            }
            return lhs.prerelease.count < rhs.prerelease.count
        }
    }
}

public enum UpdateChannel: String, Codable, CaseIterable, Sendable, Hashable, Identifiable {
    case stable
    case beta

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .stable: return "正式版"
        case .beta: return "测试版"
        }
    }
}

public struct TelemetryConsentOptions: Codable, Sendable, Equatable {
    public var crashAndErrors: Bool
    public var performanceAndAI: Bool
    public var featureUsage: Bool

    public init(
        crashAndErrors: Bool = true,
        performanceAndAI: Bool = true,
        featureUsage: Bool = true
    ) {
        self.crashAndErrors = crashAndErrors
        self.performanceAndAI = performanceAndAI
        self.featureUsage = featureUsage
    }

    public static let allEnabled = TelemetryConsentOptions(
        crashAndErrors: true,
        performanceAndAI: true,
        featureUsage: true
    )

    public static let allDisabled = TelemetryConsentOptions(
        crashAndErrors: false,
        performanceAndAI: false,
        featureUsage: false
    )

    /// 测试版频道强制保留崩溃与性能诊断以定位问题，功能使用统计仍由用户自由控制。
    public func effective(for channel: UpdateChannel) -> TelemetryConsentOptions {
        switch channel {
        case .stable:
            return self
        case .beta:
            return TelemetryConsentOptions(
                crashAndErrors: true,
                performanceAndAI: true,
                featureUsage: featureUsage
            )
        }
    }

    public var isAnyEnabled: Bool {
        crashAndErrors || performanceAndAI || featureUsage
    }
}

public struct TelemetryPipelineCounts: Codable, Sendable, Equatable {
    public var ocrDone: Int
    public var ocrFailed: Int
    public var siglipDone: Int
    public var siglipFailed: Int
    public var faceDone: Int
    public var faceFailed: Int
    public var videoDone: Int
    public var videoFailed: Int
    public var thumbDone: Int
    public var thumbFailed: Int

    enum CodingKeys: String, CodingKey {
        case ocrDone = "ocr_done"
        case ocrFailed = "ocr_failed"
        case siglipDone = "siglip_done"
        case siglipFailed = "siglip_failed"
        case faceDone = "face_done"
        case faceFailed = "face_failed"
        case videoDone = "video_done"
        case videoFailed = "video_failed"
        case thumbDone = "thumb_done"
        case thumbFailed = "thumb_failed"
    }

    public init(
        ocrDone: Int = 0, ocrFailed: Int = 0,
        siglipDone: Int = 0, siglipFailed: Int = 0,
        faceDone: Int = 0, faceFailed: Int = 0,
        videoDone: Int = 0, videoFailed: Int = 0,
        thumbDone: Int = 0, thumbFailed: Int = 0
    ) {
        self.ocrDone = ocrDone
        self.ocrFailed = ocrFailed
        self.siglipDone = siglipDone
        self.siglipFailed = siglipFailed
        self.faceDone = faceDone
        self.faceFailed = faceFailed
        self.videoDone = videoDone
        self.videoFailed = videoFailed
        self.thumbDone = thumbDone
        self.thumbFailed = thumbFailed
    }
}

public struct TelemetryReportPayload: Codable, Sendable, Equatable {
    public let installId: String
    public let appVersion: String
    public let channel: String
    public let osVersion: String
    public let arch: String
    public let chipTier: String
    public let ramGb: Int
    public let libraryBucket: String
    public let eventType: String
    public let totalAssets: Int
    public let pipelines: TelemetryPipelineCounts
    public let coremlCircuitTrips: Int
    public let errorCodes: [String: Int]
    public let featureCounts: [String: Int]

    enum CodingKeys: String, CodingKey {
        case installId = "install_id"
        case appVersion = "app_version"
        case channel
        case osVersion = "os_version"
        case arch
        case chipTier = "chip_tier"
        case ramGb = "ram_gb"
        case libraryBucket = "library_bucket"
        case eventType = "event_type"
        case totalAssets = "total_assets"
        case pipelines
        case coremlCircuitTrips = "coreml_circuit_trips"
        case errorCodes = "error_codes"
        case featureCounts = "feature_counts"
    }

    public init(
        installId: String,
        appVersion: String,
        channel: String = UpdateChannel.stable.rawValue,
        osVersion: String,
        arch: String,
        chipTier: String,
        ramGb: Int,
        libraryBucket: String,
        eventType: String,
        totalAssets: Int,
        pipelines: TelemetryPipelineCounts,
        coremlCircuitTrips: Int = 0,
        errorCodes: [String: Int] = [:],
        featureCounts: [String: Int] = [:]
    ) {
        self.installId = installId
        self.appVersion = appVersion
        self.channel = channel
        self.osVersion = osVersion
        self.arch = arch
        self.chipTier = chipTier
        self.ramGb = ramGb
        self.libraryBucket = libraryBucket
        self.eventType = eventType
        self.totalAssets = totalAssets
        self.pipelines = pipelines
        self.coremlCircuitTrips = coremlCircuitTrips
        self.errorCodes = errorCodes
        self.featureCounts = featureCounts
    }

    public static func libraryBucket(for count: Int) -> String {
        switch max(0, count) {
        case 0: return "0"
        case 1...1_000: return "1-1k"
        case 1_001...10_000: return "1k-10k"
        case 10_001...50_000: return "10k-50k"
        default: return "50k+"
        }
    }

    public func prettyJSONString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

public struct ReleaseUpdateInfo: Codable, Sendable, Equatable {
    public let version: String
    public let channel: String?
    public let build: String?
    public let tag: String?
    public let publishedAt: String?
    public let notes: String?
    public let downloadUrl: String
    public let sha256: String
    public let byteSize: Int64
    public let ed25519Sig: String
    public let minMacos: String?

    enum CodingKeys: String, CodingKey {
        case version
        case channel
        case build
        case tag
        case publishedAt = "published_at"
        case notes
        case downloadUrl = "download_url"
        case sha256
        case byteSize = "byte_size"
        case ed25519Sig = "ed25519_sig"
        case minMacos = "min_macos"
    }

    public init(
        version: String,
        channel: String? = nil,
        build: String? = nil,
        tag: String? = nil,
        publishedAt: String? = nil,
        notes: String? = nil,
        downloadUrl: String,
        sha256: String,
        byteSize: Int64,
        ed25519Sig: String,
        minMacos: String? = nil
    ) {
        self.version = version
        self.channel = channel
        self.build = build
        self.tag = tag
        self.publishedAt = publishedAt
        self.notes = notes
        self.downloadUrl = downloadUrl
        self.sha256 = sha256
        self.byteSize = byteSize
        self.ed25519Sig = ed25519Sig
        self.minMacos = minMacos
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decode(String.self, forKey: .version)
        self.channel = try c.decodeIfPresent(String.self, forKey: .channel)
        if let strBuild = try? c.decodeIfPresent(String.self, forKey: .build) {
            self.build = strBuild
        } else if let intBuild = try? c.decodeIfPresent(Int.self, forKey: .build) {
            self.build = String(intBuild)
        } else {
            self.build = nil
        }
        self.tag = try c.decodeIfPresent(String.self, forKey: .tag)
        self.publishedAt = try c.decodeIfPresent(String.self, forKey: .publishedAt)
        self.notes = try c.decodeIfPresent(String.self, forKey: .notes)
        self.downloadUrl = try c.decode(String.self, forKey: .downloadUrl)
        self.sha256 = try c.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        self.byteSize = try c.decodeIfPresent(Int64.self, forKey: .byteSize) ?? 0
        self.ed25519Sig = try c.decodeIfPresent(String.self, forKey: .ed25519Sig) ?? ""
        self.minMacos = try c.decodeIfPresent(String.self, forKey: .minMacos)
    }
}

public struct RemoteAnnouncement: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let body: String
    public let severity: String
    public let minVersion: String?
    public let maxVersion: String?
    public let actionLabel: String?
    public let actionUrl: String?
    public let dismissible: Bool
    public let expiresAt: String?
    public let createdAt: String?

    enum CodingKeys: String, CodingKey {
        case id, title, body, severity
        case minVersion = "min_version"
        case maxVersion = "max_version"
        case actionLabel = "action_label"
        case actionUrl = "action_url"
        case dismissible
        case expiresAt = "expires_at"
        case createdAt = "created_at"
    }

    public init(
        id: String,
        title: String,
        body: String,
        severity: String = "info",
        minVersion: String? = nil,
        maxVersion: String? = nil,
        actionLabel: String? = nil,
        actionUrl: String? = nil,
        dismissible: Bool = true,
        expiresAt: String? = nil,
        createdAt: String? = nil
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.severity = severity
        self.minVersion = minVersion
        self.maxVersion = maxVersion
        self.actionLabel = actionLabel
        self.actionUrl = actionUrl
        self.dismissible = dismissible
        self.expiresAt = expiresAt
        self.createdAt = createdAt
    }
}

public struct CloudManifestResponse: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let generatedAt: String?
    public let releasePublicKey: String?
    public let latestRelease: ReleaseUpdateInfo?
    public let announcements: [RemoteAnnouncement]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case releasePublicKey = "release_public_key"
        case latestRelease = "latest_release"
        case announcements
    }

    public init(
        schemaVersion: Int = 1,
        generatedAt: String? = nil,
        releasePublicKey: String? = nil,
        latestRelease: ReleaseUpdateInfo? = nil,
        announcements: [RemoteAnnouncement] = []
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.releasePublicKey = releasePublicKey
        self.latestRelease = latestRelease
        self.announcements = announcements
    }
}

public enum ReleaseSignatureError: LocalizedError, Sendable {
    case missingSignature
    case invalidPublicKey
    case invalidSignatureEncoding
    case byteSizeMismatch(expected: Int64, actual: Int64)
    case sha256Mismatch(expected: String, actual: String)
    case signatureInvalid

    public var errorDescription: String? {
        switch self {
        case .missingSignature: return "更新包缺少 Ed25519 数字签名，已拒绝安装。"
        case .invalidPublicKey: return "内置发布验签公钥无效。"
        case .invalidSignatureEncoding: return "更新包签名编码无效，已拒绝安装。"
        case .byteSizeMismatch(let e, let a): return "更新包大小不匹配（预期 \(e) 字节，实际 \(a) 字节）。"
        case .sha256Mismatch: return "更新包 SHA-256 校验失败，已拒绝安装。"
        case .signatureInvalid: return "更新包 Ed25519 签名验证未通过，已拒绝安装。"
        }
    }
}

public enum ReleaseSignatureVerifier {
    public static func sha256AndSize(for fileURL: URL) throws -> (sha256: String, byteSize: Int64) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        let chunkSize = 1_048_576
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            totalBytes += Int64(chunk.count)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, totalBytes)
    }

    public static func verifySignature(
        version: String,
        sha256: String,
        byteSize: Int64,
        signatureBase64: String,
        publicKeyBase64: String = CloudServiceConfig.releasePublicKeyBase64
    ) throws {
        let sigTrimmed = signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sigTrimmed.isEmpty else { throw ReleaseSignatureError.missingSignature }
        guard let pubData = Data(base64Encoded: publicKeyBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData) else {
            throw ReleaseSignatureError.invalidPublicKey
        }
        guard let sigData = Data(base64Encoded: sigTrimmed) else {
            throw ReleaseSignatureError.invalidSignatureEncoding
        }
        let canonical = CloudServiceConfig.canonicalReleaseMessage(
            version: version,
            sha256: sha256,
            byteSize: byteSize
        )
        guard publicKey.isValidSignature(sigData, for: Data(canonical.utf8)) else {
            throw ReleaseSignatureError.signatureInvalid
        }
    }

    public static func verifyFile(
        at fileURL: URL,
        against release: ReleaseUpdateInfo,
        publicKeyBase64: String = CloudServiceConfig.releasePublicKeyBase64
    ) throws {
        guard !release.ed25519Sig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ReleaseSignatureError.missingSignature
        }
        let digest = try sha256AndSize(for: fileURL)
        if release.byteSize > 0 && digest.byteSize != release.byteSize {
            throw ReleaseSignatureError.byteSizeMismatch(expected: release.byteSize, actual: digest.byteSize)
        }
        let expectedHash = release.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard digest.sha256 == expectedHash else {
            throw ReleaseSignatureError.sha256Mismatch(expected: expectedHash, actual: digest.sha256)
        }
        try verifySignature(
            version: release.version,
            sha256: digest.sha256,
            byteSize: digest.byteSize,
            signatureBase64: release.ed25519Sig,
            publicKeyBase64: publicKeyBase64
        )
    }
}
