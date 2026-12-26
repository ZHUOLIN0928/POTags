import Foundation
import Darwin

// MARK: - JSON-RPC 2.0 Wire Envelopes (NDJSON Framing)

public struct JSONRPCRequest<Params: Encodable & Sendable>: Encodable, Sendable {
    public let jsonrpc: String = "2.0"
    public let id: String
    public let method: String
    public let params: Params

    public init(id: String, method: RPCMethodName, params: Params) {
        self.id = id
        self.method = method.rawValue
        self.params = params
    }

    public init(id: String, methodName: String, params: Params) {
        self.id = id
        self.method = methodName
        self.params = params
    }
}

public struct JSONRPCErrorObject: Codable, Sendable, Equatable {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct JSONRPCResponse<Result: Decodable & Sendable>: Decodable, Sendable {
    public let jsonrpc: String
    public let id: String?
    public let result: Result?
    public let error: JSONRPCErrorObject?
}

public enum JSONRPCCodec {
    public static func encodeNDJSONRequest<Params: Encodable & Sendable>(
        id: String,
        method: RPCMethodName,
        params: Params
    ) throws -> Data {
        try encodeNDJSONRequest(id: id, methodName: method.rawValue, params: params)
    }

    public static func encodeNDJSONRequest<Params: Encodable & Sendable>(
        id: String,
        methodName: String,
        params: Params,
        encoder: JSONEncoder? = nil
    ) throws -> Data {
        let request = JSONRPCRequest(id: id, methodName: methodName, params: params)
        let effectiveEncoder = encoder ?? JSONEncoder()
        var payload = try effectiveEncoder.encode(request)
        payload.append(0x0A) // newline delimiter
        return payload
    }

    public static func decodeNDJSONResponse<Result: Decodable & Sendable>(
        _ data: Data,
        as type: Result.Type = Result.self,
        decoder: JSONDecoder? = nil
    ) throws -> Result {
        let trimmed: Data
        if let newlineIndex = data.firstIndex(of: 0x0A) {
            trimmed = data.prefix(upTo: newlineIndex)
        } else {
            trimmed = data
        }

        let effectiveDecoder = decoder ?? JSONDecoder()
        let response: JSONRPCResponse<Result>
        do {
            response = try effectiveDecoder.decode(JSONRPCResponse<Result>.self, from: trimmed)
        } catch {
            throw POTagsBackendError.decodingError(error.localizedDescription)
        }

        if let rpcError = response.error {
            let mapped = RPCErrorCode(rawValue: rpcError.code)
            throw POTagsBackendError.rpc(
                code: mapped,
                rawCode: rpcError.code,
                message: rpcError.message
            )
        }

        guard let result = response.result else {
            throw POTagsBackendError.decodingError("JSON-RPC 响应既不包含 result 也不包含 error")
        }
        return result
    }
}

// MARK: - Transport Abstraction (Injectable for Unit Tests & Real Unix Domain Socket)

public protocol RPCFrameTransport: Sendable {
    func sendAndReceive(_ frame: Data) async throws -> Data
}

public struct POSIXUnixSocketTransport: RPCFrameTransport {
    public let socketPath: String
    public let timeoutSeconds: TimeInterval

    public init(socketPath: String, timeoutSeconds: TimeInterval = 15.0) {
        self.socketPath = socketPath
        self.timeoutSeconds = timeoutSeconds
    }

    public func sendAndReceive(_ frame: Data) async throws -> Data {
        let path = socketPath
        let timeout = timeoutSeconds
        return try await Task.detached(priority: .userInitiated) {
            try Self.performBlockingExchange(socketPath: path, frame: frame, timeoutSeconds: timeout)
        }.value
    }

    private static func performBlockingExchange(
        socketPath: String,
        frame: Data,
        timeoutSeconds: TimeInterval
    ) throws -> Data {
        guard !socketPath.isEmpty else {
            throw POTagsBackendError.socketUnavailable(path: socketPath, reason: "Socket 路径为空")
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POTagsBackendError.socketUnavailable(
                path: socketPath,
                reason: String(cString: strerror(errno))
            )
        }
        defer { Darwin.close(fd) }

        var tv = timeval(
            tv_sec: Int(timeoutSeconds),
            tv_usec: __darwin_suseconds_t((timeoutSeconds - floor(timeoutSeconds)) * 1_000_000)
        )
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            throw POTagsBackendError.socketUnavailable(path: socketPath, reason: "Unix Socket 路径超出系统长度限制")
        }

        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuffer in
            rawBuffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in pathBytes.enumerated() {
                rawBuffer[index] = byte
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }

        guard connectResult == 0 else {
            let reason = String(cString: strerror(errno))
            throw POTagsBackendError.socketUnavailable(path: socketPath, reason: reason)
        }

        // Write full NDJSON frame
        try frame.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalSent = 0
            while totalSent < frame.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), frame.count - totalSent, 0)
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

        // Read until newline or EOF (64 KB chunks; scan only the newly received slice)
        var responseBuffer = Data()
        responseBuffer.reserveCapacity(65536)
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let received = Darwin.recv(fd, &chunk, chunk.count, 0)
            if received < 0 {
                if errno == EINTR { continue }
                throw POTagsBackendError.transportError("读取响应失败：\(String(cString: strerror(errno)))")
            }
            if received == 0 {
                break
            }
            let newSlice = chunk[0..<received]
            if let newlineIdx = newSlice.firstIndex(of: 0x0A) {
                responseBuffer.append(contentsOf: newSlice[0...newlineIdx])
                break
            }
            responseBuffer.append(contentsOf: newSlice)
        }

        guard !responseBuffer.isEmpty else {
            throw POTagsBackendError.transportError("potagsd 返回了空响应")
        }
        return responseBuffer
    }
}

// MARK: - Complete 16-Method UnixSocketRPCBackend

public actor UnixSocketRPCBackend: POTagsBackendClient {
    public static let defaultSocketPath: String = {
        if let env = ProcessInfo.processInfo.environment["POTAGS_SOCKET"], !env.isEmpty {
            return env
        }
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("potagsd.sock").path
    }()

    /// Bound transport, not the potentially edited address in Settings.
    public nonisolated let boundSocketPath: String?
    private let transport: any RPCFrameTransport
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var nextRequestSequence: Int = 1

    public init(socketPath: String = UnixSocketRPCBackend.defaultSocketPath, timeoutSeconds: TimeInterval = 15.0) {
        self.boundSocketPath = socketPath
        self.transport = MultiplexedUnixSocketTransport(socketPath: socketPath, timeoutSeconds: timeoutSeconds)
    }

    public init(transport: any RPCFrameTransport) {
        if let multiplexed = transport as? MultiplexedUnixSocketTransport {
            self.boundSocketPath = multiplexed.socketPath
        } else if let posix = transport as? POSIXUnixSocketTransport {
            self.boundSocketPath = posix.socketPath
        } else {
            self.boundSocketPath = nil
        }
        self.transport = transport
    }

    deinit {
        (transport as? MultiplexedUnixSocketTransport)?.close()
    }

    public nonisolated func setEventNotificationHandler(_ handler: (@Sendable (Data) -> Void)?) {
        (transport as? MultiplexedUnixSocketTransport)?.setNotificationHandler(handler)
    }

    public func eventsSubscribe() async throws -> EventsSubscribeResult {
        try await callRaw(methodName: "events.subscribe", params: EmptyParams())
    }

    public nonisolated func closeTransport() {
        (transport as? MultiplexedUnixSocketTransport)?.close()
    }

    private func call<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        method: RPCMethodName,
        params: Params,
        resultType: Result.Type = Result.self
    ) async throws -> Result {
        try await callRaw(methodName: method.rawValue, params: params, resultType: resultType)
    }

    func callRaw<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        methodName: String,
        params: Params,
        resultType: Result.Type = Result.self
    ) async throws -> Result {
        let reqId = "req-\(nextRequestSequence)"
        nextRequestSequence += 1
        let frame = try JSONRPCCodec.encodeNDJSONRequest(
            id: reqId,
            methodName: methodName,
            params: params,
            encoder: encoder
        )
        let reply = try await transport.sendAndReceive(frame)
        return try JSONRPCCodec.decodeNDJSONResponse(reply, as: resultType, decoder: decoder)
    }

    // 1. system.ping
    public func systemPing() async throws -> SystemPingResult {
        try await call(method: .systemPing, params: EmptyParams())
    }

    // 2. library.create
    public func libraryCreate(_ params: LibraryCreateParams) async throws -> LibraryCreateResult {
        try await call(method: .libraryCreate, params: params)
    }

    // 3. library.mount_root
    public func libraryMountRoot(_ params: LibraryMountRootParams) async throws -> LibraryMountRootResult {
        try await call(method: .libraryMountRoot, params: params)
    }

    // 4. library.merge
    public func libraryMerge(_ params: LibraryMergeParams) async throws -> LibraryMergeResult {
        try await call(method: .libraryMerge, params: params)
    }

    // 5. library.unmerge
    public func libraryUnmerge(_ params: LibraryUnmergeParams) async throws -> LibraryUnmergeResult {
        try await call(method: .libraryUnmerge, params: params)
    }

    // 6. library.export_index
    public func libraryExportIndex(_ params: LibraryExportIndexParams) async throws -> LibraryExportIndexResult {
        try await call(method: .libraryExportIndex, params: params)
    }

    // 7. library.import_remap
    public func libraryImportRemap(_ params: LibraryImportRemapParams) async throws -> LibraryImportRemapResult {
        try await call(method: .libraryImportRemap, params: params)
    }

    // 8. assets.list
    public func assetsList(_ params: AssetsListParams) async throws -> AssetsListResult {
        try await call(method: .assetsList, params: params)
    }

    // 9. assets.detail
    public func assetsDetail(_ params: AssetsDetailParams) async throws -> AssetsDetailResult {
        try await call(method: .assetsDetail, params: params)
    }

    // 10. assets.upsert_signal
    public func assetsUpsertSignal(_ params: AssetsUpsertSignalParams) async throws -> AssetsUpsertSignalResult {
        try await call(method: .assetsUpsertSignal, params: params)
    }

    // 11. search.query
    public func searchQuery(_ params: SearchQueryParams) async throws -> SearchQueryResult {
        try await call(method: .searchQuery, params: params)
    }

    // 12. albums.list
    public func albumsList(_ params: AlbumsListParams) async throws -> AlbumsListResult {
        try await call(method: .albumsList, params: params)
    }

    // 13. jobs.status
    public func jobsStatus(_ params: JobsStatusParams) async throws -> JobsStatusResult {
        try await call(method: .jobsStatus, params: params)
    }

    // 14. jobs.set_policy
    public func jobsSetPolicy(_ params: JobsSetPolicyParams) async throws -> JobsSetPolicyResult {
        try await call(method: .jobsSetPolicy, params: params)
    }

    // 15. export.create
    public func exportCreate(_ params: ExportCreateParams) async throws -> ExportCreateResult {
        try await call(method: .exportCreate, params: params)
    }

    // 16. export.restore_encrypted
    public func exportRestoreEncrypted(_ params: ExportRestoreEncryptedParams) async throws -> ExportRestoreEncryptedResult {
        try await call(method: .exportRestoreEncrypted, params: params)
    }

    // MARK: - Package C Private Vault RPCs (9 Backward-Compatible Methods)

    public func vaultStatus(_ params: VaultStatusParams) async throws -> VaultStatusResult {
        try await callRaw(methodName: VaultRPCMethodName.status.rawValue, params: params)
    }

    public func vaultSetup(_ params: VaultSetupParams) async throws -> VaultSetupResult {
        try await callRaw(methodName: VaultRPCMethodName.setup.rawValue, params: params)
    }

    public func vaultUnlock(_ params: VaultUnlockParams) async throws -> VaultUnlockResult {
        try await callRaw(methodName: VaultRPCMethodName.unlock.rawValue, params: params)
    }

    public func vaultLock(_ params: VaultLockParams) async throws -> VaultLockResult {
        try await callRaw(methodName: VaultRPCMethodName.lock.rawValue, params: params)
    }

    public func vaultChangePassphrase(_ params: VaultChangePassphraseParams) async throws -> VaultChangePassphraseResult {
        try await callRaw(methodName: VaultRPCMethodName.changePassphrase.rawValue, params: params)
    }

    public func vaultMoveIn(_ params: VaultMoveParams) async throws -> VaultMoveInResult {
        try await callRaw(methodName: VaultRPCMethodName.moveIn.rawValue, params: params)
    }

    public func vaultMoveOut(_ params: VaultMoveParams) async throws -> VaultMoveOutResult {
        try await callRaw(methodName: VaultRPCMethodName.moveOut.rawValue, params: params)
    }

    public func vaultList(_ params: VaultListParams) async throws -> VaultListResult {
        try await callRaw(methodName: VaultRPCMethodName.list.rawValue, params: params)
    }

    public func vaultPreview(_ params: VaultPreviewParams) async throws -> VaultPreviewResult {
        try await callRaw(methodName: VaultRPCMethodName.preview.rawValue, params: params)
    }
}
