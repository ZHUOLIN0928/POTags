import Darwin
import Foundation

public struct SanitizedHardwareProfile: Sendable, Equatable {
    public let osVersion: String
    public let arch: String
    public let chipTier: String
    public let ramGb: Int

    public init(osVersion: String, arch: String, chipTier: String, ramGb: Int) {
        self.osVersion = osVersion
        self.arch = arch
        self.chipTier = chipTier
        self.ramGb = ramGb
    }
}

public enum TelemetryService {
    public static let installIdKey = "potags.telemetry.installId"
    public static let lastSentAtKey = "potags.telemetry.lastSentAt"
    public static let minimumHeartbeatInterval: TimeInterval = 12 * 3600

    private static let errorCodeRegex = try? NSRegularExpression(pattern: "^[a-z0-9_]{1,48}$")

    public static func installId(defaults: UserDefaults = .standard) -> String {
        if let existing = defaults.string(forKey: installIdKey),
           UUID(uuidString: existing) != nil {
            return existing
        }
        let fresh = UUID().uuidString.lowercased()
        defaults.set(fresh, forKey: installIdKey)
        return fresh
    }

    @discardableResult
    public static func resetInstallId(defaults: UserDefaults = .standard) -> String {
        let fresh = UUID().uuidString.lowercased()
        defaults.set(fresh, forKey: installIdKey)
        defaults.removeObject(forKey: lastSentAtKey)
        return fresh
    }

    public static func lastSentAt(defaults: UserDefaults = .standard) -> Date? {
        let ts = defaults.double(forKey: lastSentAtKey)
        return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    public static func sanitizedHardwareProfile() -> SanitizedHardwareProfile {
        let ver = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(ver.majorVersion).\(ver.minorVersion).\(ver.patchVersion)"

        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif

        let rawBrand = sysctlString("machdep.cpu.brand_string") ?? ""
        let chipTier = normalizeChipTier(rawBrand: rawBrand, arch: arch)

        var memBytes: UInt64 = 0
        var memSize = MemoryLayout<UInt64>.size
        let ramGb: Int
        if sysctlbyname("hw.memsize", &memBytes, &memSize, nil, 0) == 0, memBytes > 0 {
            let gb = Double(memBytes) / 1_073_741_824.0
            ramGb = max(1, Int(gb.rounded()))
        } else {
            ramGb = max(1, Int((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0).rounded()))
        }

        return SanitizedHardwareProfile(
            osVersion: osVersion,
            arch: arch,
            chipTier: chipTier,
            ramGb: ramGb
        )
    }

    static func normalizeChipTier(rawBrand: String, arch: String) -> String {
        let trimmed = rawBrand.trimmingCharacters(in: .whitespacesAndNewlines)
        if let regex = try? NSRegularExpression(pattern: #"Apple M\d+(?:\s+(?:Pro|Max|Ultra))?"#, options: []),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let range = Range(match.range, in: trimmed) {
            return String(trimmed[range])
        }
        if arch == "arm64" {
            return "Apple Silicon"
        }
        if arch == "x86_64" {
            return "Intel x86_64"
        }
        return "Unknown"
    }

    public static func sanitizeErrorCodes(_ raw: [String: Int]) -> [String: Int] {
        var result: [String: Int] = [:]
        for (key, value) in raw {
            guard value > 0, isSafeToken(key) else { continue }
            result[key] = value
        }
        return result
    }

    private static func isSafeToken(_ value: String) -> Bool {
        guard let regex = errorCodeRegex else { return false }
        let range = NSRange(value.startIndex..., in: value)
        return regex.firstMatch(in: value, range: range) != nil
    }

    public static func buildPayload(
        jobsStatus: JobsStatusResult?,
        totalOnlineAssets: Int,
        eventType: String = "heartbeat",
        errorCodes: [String: Int] = [:],
        coremlCircuitTrips: Int = 0,
        appVersion: String = CloudServiceConfig.currentAppVersion,
        defaults: UserDefaults = .standard,
        hardware: SanitizedHardwareProfile = sanitizedHardwareProfile()
    ) -> TelemetryReportPayload {
        var counts = TelemetryPipelineCounts()
        if let jobs = jobsStatus?.jobs {
            for job in jobs {
                let done = max(0, job.processedItems)
                let failed = max(0, job.failedItems)
                switch job.jobType {
                case "ocr_extract":
                    counts.ocrDone += done
                    counts.ocrFailed += failed
                case "semantic_embed":
                    counts.siglipDone += done
                    counts.siglipFailed += failed
                case "face_cluster":
                    counts.faceDone += done
                    counts.faceFailed += failed
                case "video_timeline":
                    counts.videoDone += done
                    counts.videoFailed += failed
                case "thumbnail_gen":
                    counts.thumbDone += done
                    counts.thumbFailed += failed
                default:
                    break
                }
            }
        }

        let safeAssets = max(0, totalOnlineAssets)
        let safeEvent = isSafeToken(eventType) ? eventType : "heartbeat"
        let safeCodes = sanitizeErrorCodes(errorCodes)

        return TelemetryReportPayload(
            installId: installId(defaults: defaults),
            appVersion: appVersion,
            osVersion: hardware.osVersion,
            arch: hardware.arch,
            chipTier: hardware.chipTier,
            ramGb: hardware.ramGb,
            libraryBucket: TelemetryReportPayload.libraryBucket(for: safeAssets),
            eventType: safeEvent,
            totalAssets: safeAssets,
            pipelines: counts,
            coremlCircuitTrips: max(0, coremlCircuitTrips),
            errorCodes: safeCodes
        )
    }

    @discardableResult
    public static func sendIfDue(
        endpointURL: String = CloudServiceConfig.defaultEndpointURL,
        enabled: Bool,
        jobsStatus: JobsStatusResult?,
        totalOnlineAssets: Int,
        eventType: String = "heartbeat",
        errorCodes: [String: Int] = [:],
        coremlCircuitTrips: Int = 0,
        force: Bool = false,
        now: Date = Date(),
        defaults: UserDefaults = .standard,
        session: URLSession = .shared
    ) async -> (sent: Bool, sentAt: Date?) {
        guard enabled else { return (false, nil) }

        if !force && eventType == "heartbeat",
           let last = lastSentAt(defaults: defaults),
           now.timeIntervalSince(last) < minimumHeartbeatInterval {
            return (false, last)
        }

        let trimmedBase = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmedBase.hasSuffix("/") ? String(trimmedBase.dropLast()) : trimmedBase
        guard let url = URL(string: "\(base)/v1/telemetry"),
              url.scheme?.lowercased() == "https" || url.host == "127.0.0.1" || url.host == "localhost" else {
            return (false, nil)
        }

        let payload = buildPayload(
            jobsStatus: jobsStatus,
            totalOnlineAssets: totalOnlineAssets,
            eventType: eventType,
            errorCodes: errorCodes,
            coremlCircuitTrips: coremlCircuitTrips,
            defaults: defaults
        )

        guard let body = try? JSONEncoder().encode(payload) else {
            return (false, nil)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return (false, nil)
            }
            defaults.set(now.timeIntervalSince1970, forKey: lastSentAtKey)
            return (true, now)
        } catch {
            return (false, nil)
        }
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
