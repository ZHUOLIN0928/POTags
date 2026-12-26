import Foundation
import Darwin

/// 持久复用 Unix Domain Socket NDJSON 传输层：
/// - 维护单条持久 `AF_UNIX` `SOCK_STREAM` 长连接（按需懒建连，断线自动重连一次）；
/// - 独立读线程按 `0x0A` 拆分 NDJSON 行，按 JSON-RPC `id` 多路复用唤醒并发挂起请求；
/// - 服务端推送通知（含 `"method"` 且无 `"id"`）派发至 `notificationHandler`；
/// - 支持 `withTaskCancellationHandler` 即时取消与单请求 `DispatchWorkItem` 超时。
public final class MultiplexedUnixSocketTransport: RPCFrameTransport, @unchecked Sendable {
    public let socketPath: String
    public let timeoutSeconds: TimeInterval

    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "com.potags.rpc.uds.write")
    private let notificationQueue = DispatchQueue(label: "com.potags.rpc.uds.notify")
    private let timeoutQueue = DispatchQueue(label: "com.potags.rpc.uds.timeout")

    private var socketFD: Int32 = -1
    private var connectionGeneration: UInt64 = 0
    private var isClosed: Bool = false
    private var pending: [String: PendingEntry] = [:]
    private var notificationHandler: (@Sendable (Data) -> Void)?

    private final class PendingEntry: @unchecked Sendable {
        let id: String
        var generation: UInt64 = 0
        var isSending: Bool = false
        var isCompleted: Bool = false
        var isCancelled: Bool = false
        var continuation: CheckedContinuation<Data, Error>?
        var timeoutItem: DispatchWorkItem?

        init(id: String) {
            self.id = id
        }
    }

    public init(socketPath: String, timeoutSeconds: TimeInterval = 15.0) {
        self.socketPath = socketPath
        self.timeoutSeconds = timeoutSeconds
    }

    deinit {
        close()
    }

    public func setNotificationHandler(_ handler: (@Sendable (Data) -> Void)?) {
        withLock {
            notificationHandler = handler
        }
    }

    public func close() {
        var fdToShutdown: Int32 = -1
        var toFail: [CheckedContinuation<Data, Error>] = []
        lock.lock()
        if !isClosed {
            isClosed = true
            fdToShutdown = socketFD
            socketFD = -1
            connectionGeneration &+= 1
            for entry in Array(pending.values) {
                if let cont = takeContinuationLocked(for: entry) {
                    toFail.append(cont)
                }
            }
            pending.removeAll()
        }
        lock.unlock()

        if fdToShutdown >= 0 {
            _ = Darwin.shutdown(fdToShutdown, SHUT_RDWR)
        }
        for cont in toFail {
            cont.resume(throwing: POTagsBackendError.transportError("RPC 传输已关闭"))
        }
    }

    public func sendAndReceive(_ frame: Data) async throws -> Data {
        guard let reqID = Self.extractRequestID(fromJSONData: frame) else {
            throw POTagsBackendError.transportError("JSON-RPC 请求缺少有效 id")
        }
        let payload: Data
        if frame.last == 0x0A {
            payload = frame
        } else {
            var framed = frame
            framed.append(0x0A)
            payload = framed
        }

        let entry = PendingEntry(id: reqID)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if isClosed {
                    entry.isCompleted = true
                    lock.unlock()
                    continuation.resume(throwing: POTagsBackendError.transportError("RPC 传输已关闭"))
                    return
                }
                if entry.isCancelled || Task.isCancelled {
                    entry.isCompleted = true
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if pending[reqID] != nil {
                    entry.isCompleted = true
                    lock.unlock()
                    continuation.resume(throwing: POTagsBackendError.transportError("重复的 JSON-RPC 请求 id: \(reqID)"))
                    return
                }

                entry.continuation = continuation
                pending[reqID] = entry
                if timeoutSeconds > 0 {
                    let item = DispatchWorkItem { [weak self, weak entry] in
                        guard let self, let entry else { return }
                        self.failEntry(
                            entry,
                            error: POTagsBackendError.transportError("请求超时（\(Int(self.timeoutSeconds.rounded()))s）")
                        )
                    }
                    entry.timeoutItem = item
                    timeoutQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: item)
                }
                lock.unlock()

                writeQueue.async { [weak self] in
                    self?.sendEntry(entry, payload: payload)
                }
            }
        } onCancel: {
            self.cancelEntry(entry)
        }
    }

    // MARK: - Write & Reconnect Pipeline (writeQueue)

    private func sendEntry(_ entry: PendingEntry, payload: Data) {
        lock.lock()
        if entry.isCompleted || entry.isCancelled {
            lock.unlock()
            return
        }
        if isClosed {
            let cont = takeContinuationLocked(for: entry)
            lock.unlock()
            cont?.resume(throwing: POTagsBackendError.transportError("RPC 传输已关闭"))
            return
        }
        entry.isSending = true
        lock.unlock()

        do {
            let (fd, gen, reusedExisting) = try acquireConnectionForWrite()
            lock.lock()
            if entry.isCompleted || entry.isCancelled {
                entry.isSending = false
                lock.unlock()
                return
            }
            entry.generation = gen
            lock.unlock()

            do {
                try Self.writeAll(fd: fd, payload: payload)
                finishSendSuccess(entry: entry, generation: gen)
            } catch let firstError {
                guard reusedExisting else {
                    failAfterSend(entry: entry, generation: gen, error: firstError)
                    return
                }
                invalidateSocket(expectedGeneration: gen)
                do {
                    let (newFD, newGen, _) = try acquireConnectionForWrite()
                    lock.lock()
                    if entry.isCompleted || entry.isCancelled {
                        entry.isSending = false
                        lock.unlock()
                        return
                    }
                    entry.generation = newGen
                    lock.unlock()
                    try Self.writeAll(fd: newFD, payload: payload)
                    finishSendSuccess(entry: entry, generation: newGen)
                } catch {
                    failAfterSend(entry: entry, generation: nil, error: error)
                }
            }
        } catch {
            failAfterSend(entry: entry, generation: nil, error: error)
        }
    }

    private func finishSendSuccess(entry: PendingEntry, generation: UInt64) {
        var contToFail: CheckedContinuation<Data, Error>?
        lock.lock()
        entry.isSending = false
        if !entry.isCompleted && (isClosed || socketFD < 0 || connectionGeneration != generation) {
            contToFail = takeContinuationLocked(for: entry)
        }
        lock.unlock()
        contToFail?.resume(throwing: POTagsBackendError.transportError("potagsd 连接已断开"))
    }

    private func failAfterSend(entry: PendingEntry, generation: UInt64?, error: Error) {
        if let gen = generation {
            invalidateSocket(expectedGeneration: gen)
        }
        lock.lock()
        entry.isSending = false
        let cont = takeContinuationLocked(for: entry)
        lock.unlock()
        cont?.resume(throwing: error)
    }

    private func acquireConnectionForWrite() throws -> (fd: Int32, generation: UInt64, reused: Bool) {
        lock.lock()
        if isClosed {
            lock.unlock()
            throw POTagsBackendError.transportError("RPC 传输已关闭")
        }
        if socketFD >= 0 {
            let existing = (socketFD, connectionGeneration, true)
            lock.unlock()
            return existing
        }
        lock.unlock()

        let newFD = try openUnixSocket(socketPath: socketPath, sendTimeout: timeoutSeconds)
        lock.lock()
        if isClosed {
            lock.unlock()
            Darwin.close(newFD)
            throw POTagsBackendError.transportError("RPC 传输已关闭")
        }
        if socketFD >= 0 {
            let existing = (socketFD, connectionGeneration, true)
            lock.unlock()
            Darwin.close(newFD)
            return existing
        }
        connectionGeneration &+= 1
        let gen = connectionGeneration
        socketFD = newFD
        lock.unlock()

        let reader = Thread { [weak self] in
            self?.runReaderLoop(fd: newFD, generation: gen)
        }
        reader.name = "com.potags.rpc.uds.reader.\(gen)"
        reader.start()

        return (newFD, gen, false)
    }

    // MARK: - Reader Loop & Demultiplexing

    private func runReaderLoop(fd: Int32, generation: UInt64) {
        defer { Darwin.close(fd) }
        var readBuffer = Data()
        readBuffer.reserveCapacity(65536)
        var chunk = [UInt8](repeating: 0, count: 65536)

        while true {
            let shouldStop = withLock { isClosed || connectionGeneration != generation }
            if shouldStop { break }

            let received = Darwin.recv(fd, &chunk, chunk.count, 0)
            if received < 0 {
                if errno == EINTR { continue }
                break
            }
            if received == 0 {
                break
            }

            readBuffer.append(contentsOf: chunk[0..<received])
            while let newlineIdx = readBuffer.firstIndex(of: 0x0A) {
                let lineData = Data(readBuffer[readBuffer.startIndex..<newlineIdx])
                readBuffer.removeSubrange(readBuffer.startIndex...newlineIdx)
                if !Self.isBlankLine(lineData) {
                    handleIncomingLine(lineData)
                }
            }
        }

        if !Self.isBlankLine(readBuffer) {
            handleIncomingLine(readBuffer)
        }
        handleReaderExit(generation: generation)
    }

    private func handleIncomingLine(_ lineData: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
            return
        }
        if let reqID = Self.extractRequestID(from: obj) {
            var contToResume: CheckedContinuation<Data, Error>?
            lock.lock()
            if let entry = pending[reqID], let cont = takeContinuationLocked(for: entry) {
                contToResume = cont
            }
            lock.unlock()
            contToResume?.resume(returning: lineData)
        } else if obj["method"] is String {
            let handler = withLock { notificationHandler }
            if let handler {
                notificationQueue.async {
                    handler(lineData)
                }
            }
        }
    }

    private func handleReaderExit(generation: UInt64) {
        var toFail: [CheckedContinuation<Data, Error>] = []
        lock.lock()
        if connectionGeneration == generation {
            socketFD = -1
            for entry in Array(pending.values) where entry.generation == generation && !entry.isSending {
                if let cont = takeContinuationLocked(for: entry) {
                    toFail.append(cont)
                }
            }
        }
        lock.unlock()
        for cont in toFail {
            cont.resume(throwing: POTagsBackendError.transportError("potagsd 连接已断开"))
        }
    }

    // MARK: - Pending Entry & Socket Helpers

    private func cancelEntry(_ entry: PendingEntry) {
        var contToResume: CheckedContinuation<Data, Error>?
        lock.lock()
        entry.isCancelled = true
        contToResume = takeContinuationLocked(for: entry)
        lock.unlock()
        contToResume?.resume(throwing: CancellationError())
    }

    private func failEntry(_ entry: PendingEntry, error: Error) {
        lock.lock()
        let contToResume = takeContinuationLocked(for: entry)
        lock.unlock()
        contToResume?.resume(throwing: error)
    }

    private func invalidateSocket(expectedGeneration: UInt64) {
        var fdToShutdown: Int32 = -1
        var toFail: [CheckedContinuation<Data, Error>] = []
        lock.lock()
        if connectionGeneration == expectedGeneration {
            if socketFD >= 0 {
                fdToShutdown = socketFD
                socketFD = -1
            }
            connectionGeneration &+= 1
            for entry in Array(pending.values) where entry.generation == expectedGeneration && !entry.isSending {
                if let cont = takeContinuationLocked(for: entry) {
                    toFail.append(cont)
                }
            }
        }
        lock.unlock()

        if fdToShutdown >= 0 {
            _ = Darwin.shutdown(fdToShutdown, SHUT_RDWR)
        }
        for cont in toFail {
            cont.resume(throwing: POTagsBackendError.transportError("potagsd 连接已断开"))
        }
    }

    private func takeContinuationLocked(for entry: PendingEntry) -> CheckedContinuation<Data, Error>? {
        guard !entry.isCompleted else { return nil }
        entry.isCompleted = true
        let cont = entry.continuation
        entry.continuation = nil
        entry.timeoutItem?.cancel()
        entry.timeoutItem = nil
        pending.removeValue(forKey: entry.id)
        return cont
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: - POSIX Low-Level Helpers

    private func openUnixSocket(socketPath: String, sendTimeout: TimeInterval) throws -> Int32 {
        guard !socketPath.isEmpty else {
            throw POTagsBackendError.socketUnavailable(path: socketPath, reason: "Socket 路径为空")
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POTagsBackendError.socketUnavailable(path: socketPath, reason: String(cString: strerror(errno)))
        }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        if sendTimeout > 0 {
            var tv = timeval(
                tv_sec: Int(sendTimeout),
                tv_usec: __darwin_suseconds_t((sendTimeout - floor(sendTimeout)) * 1_000_000)
            )
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            Darwin.close(fd)
            throw POTagsBackendError.socketUnavailable(path: socketPath, reason: "Unix Socket 路径超出系统长度限制")
        }

        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
            rawBuffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in pathBytes.enumerated() {
                rawBuffer[index] = byte
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        var connectResult: Int32 = -1
        while true {
            connectResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, addrLen)
                }
            }
            if connectResult == 0 { break }
            if errno == EINTR { continue }
            if errno == EISCONN { break }
            let reason = String(cString: strerror(errno))
            Darwin.close(fd)
            throw POTagsBackendError.socketUnavailable(path: socketPath, reason: reason)
        }

        return fd
    }

    private static func writeAll(fd: Int32, payload: Data) throws {
        try payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalSent = 0
            while totalSent < payload.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), payload.count - totalSent, 0)
                if sent < 0 {
                    if errno == EINTR { continue }
                    throw POTagsBackendError.transportError("写入失败：\(String(cString: strerror(errno)))")
                }
                if sent == 0 {
                    throw POTagsBackendError.transportError("写入失败：对端已关闭连接")
                }
                totalSent += sent
            }
        }
    }

    private static func isBlankLine(_ data: Data) -> Bool {
        data.isEmpty || data.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
    }

    private static func extractRequestID(fromJSONData data: Data) -> String? {
        let trimmed: Data
        if let idx = data.firstIndex(of: 0x0A) {
            trimmed = data[data.startIndex..<idx]
        } else {
            trimmed = data
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: trimmed)) as? [String: Any] else {
            return nil
        }
        return extractRequestID(from: obj)
    }

    private static func extractRequestID(from obj: [String: Any]) -> String? {
        guard let rawID = obj["id"], !(rawID is NSNull) else {
            return nil
        }
        if let str = rawID as? String {
            return "s:\(str)"
        }
        if let num = rawID as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return "n:\(num.stringValue)"
        }
        return nil
    }
}
