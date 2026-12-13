import CryptoKit
import Foundation

extension LocalMediaScanner {
    static func readHeadTailAndHash(url: URL, fileSize: Int64) -> (hash: String, headSlice: Data) {
        let (head, tail) = readHeadAndTail(url: url, fileSize: fileSize)
        var hasher = SHA256()
        var sizeLE = fileSize.littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }
        if !head.isEmpty { hasher.update(data: head.prefix(8192)) }
        if !tail.isEmpty { hasher.update(data: tail) }
        let digest = hasher.finalize()
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return (hex, head)
    }

    static func readHeadAndTail(url: URL, fileSize: Int64) -> (Data, Data) {
        var headSlice = Data()
        var tailSlice = Data()
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let head = try? handle.read(upToCount: 96 * 1024) {
                headSlice = head
            }
            if fileSize > 112 * 1024 {
                try? handle.seek(toOffset: UInt64(fileSize - 16 * 1024))
                if let tail = try? handle.read(upToCount: 16 * 1024) {
                    tailSlice = tail
                }
            }
        }
        return (headSlice, tailSlice)
    }

    static func parseExifDate(_ raw: String, isoFormatter: ISO8601DateFormatter) -> String? {
        let key = "potags.exif.dateformatter"
        let df: DateFormatter
        if let cached = Thread.current.threadDictionary[key] as? DateFormatter {
            df = cached
        } else {
            let created = DateFormatter()
            created.locale = Locale(identifier: "en_US_POSIX")
            created.dateFormat = "yyyy:MM:dd HH:mm:ss"
            Thread.current.threadDictionary[key] = created
            df = created
        }
        if let date = df.date(from: raw) {
            return isoFormatter.string(from: date)
        }
        return nil
    }

    static func computeQuickHash(url: URL, fileSize: Int64) -> String {
        var hasher = SHA256()
        var sizeLE = fileSize.littleEndian
        withUnsafeBytes(of: &sizeLE) { hasher.update(bufferPointer: $0) }
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let head = try? handle.read(upToCount: 8192) {
                hasher.update(data: head)
            }
            if fileSize > 16384 {
                try? handle.seek(toOffset: UInt64(fileSize - 8192))
                if let tail = try? handle.read(upToCount: 8192) {
                    hasher.update(data: tail)
                }
            }
        }
        let digest = hasher.finalize()
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func relativePath(of url: URL, basePath: String) -> String {
        let full = url.standardizedFileURL.path
        if full.hasPrefix(basePath) {
            let trimmed = String(full.dropFirst(basePath.count))
            return trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        }
        return url.lastPathComponent
    }

    static func directoryOrFileSize(url: URL, fm: FileManager) -> Int64 {
        guard let children = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        return children.reduce(0) { partial, child in
            partial + Int64((try? child.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    static func mimeType(for ext: String) -> String {
        switch ext {
        case "jpg", "jpeg": return "image/jpeg"
        case "heic", "heif": return "image/heic"
        case "png": return "image/png"
        case "webp": return "image/webp"
        case "dng": return "image/x-adobe-dng"
        case "mov": return "video/quicktime"
        case "mp4", "m4v": return "video/mp4"
        case "tif", "tiff": return "image/tiff"
        default: return "application/octet-stream"
        }
    }
}
