import Foundation
import Darwin
import Testing
@testable import POTagsCore

private final class MockUnixRPCServer: @unchecked Sendable {
    let socketPath: String
    private let listenFD: Int32
    private let lock = NSLock()
    private var acceptedFDs: [Int32] = []
    private var closed = false
    private(set) var acceptCount = 0

    init() throws {
        self.socketPath = "/tmp/potags-uds-\(UUID().uuidString.prefix(8)).sock"
        unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POTagsBackendError.socketUnavailable(path: socketPath, reason: String(cString: strerror(errno)))
        }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() { raw[i] = b }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }
        guard bindRes == 0, Darwin.listen(fd, 8) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(fd)
            throw POTagsBackendError.socketUnavailable(path: socketPath, reason: reason)
        }
        self.listenFD = fd
    }

    func start(_ handler: @escaping @Sendable (Int32, Int) -> Void) {
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            while true {
                let clientFD = Darwin.accept(self.listenFD, nil, nil)
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    break
                }
                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                self.lock.lock()
                if self.closed {
                    self.lock.unlock()
                    Darwin.close(clientFD)
                    break
                }
                self.acceptCount += 1
                let index = self.acceptCount
                self.acceptedFDs.append(clientFD)
                self.lock.unlock()

                Thread.detachNewThread {
                    handler(clientFD, index)
                }
            }
        }
    }

    static func readLine(from fd: Int32, buffer: inout Data) -> Data? {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<nl])
                buffer.removeSubrange(buffer.startIndex...nl)
                return line
            }
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    static func writeLine(_ json: String, to fd: Int32) {
        var data = Data(json.utf8)
        if data.last != 0x0A { data.append(0x0A) }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                sent += n
            }
        }
    }

    func close() {
        lock.lock()
        closed = true
        let fds = acceptedFDs
        acceptedFDs.removeAll()
        lock.unlock()
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        for fd in fds {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        unlink(socketPath)
    }
}

@Suite("Binding an existing potagsd without replacing the current library on failure")
struct DaemonLibraryBindingTests {
    private let db = "/tmp/Album A/potags.sqlite"
    private let ping = SystemPingResult(engineVersion: "1", contractVersion: "1", uptimeSec: 1, dbPath: "/tmp/Album A/potags.sqlite")
    private let merged = RemoteLibrarySummary(libraryId: "merged", name: "Attached", mergeState: "merged_attached")
    private let first = RemoteLibrarySummary(libraryId: "other", name: "Other")
    private let primary = RemoteLibrarySummary(libraryId: "remote-17", name: "Default")

    @Test("Use the advertised active library, not the first row or a local prototype ID")
    func defaultLibrary() throws {
        let listing = LibraryListResult(dbPath: db, defaultLibraryId: primary.libraryId, libraries: [merged, first, primary])
        let binding = try DaemonLibraryBinding(ping: ping, listing: listing)
        #expect(binding.library == primary)
        #expect(binding.directory == "/tmp/Album A")

        let legacy = LibraryListResult(dbPath: db, defaultLibraryId: nil, libraries: [merged, first])
        #expect(try DaemonLibraryBinding(ping: ping, listing: legacy).library == first)
    }

    @Test("Reject empty, attached, dangling and switched targets before binding")
    func invalidLibrary() {
        for listing in [
            LibraryListResult(dbPath: db, defaultLibraryId: nil, libraries: []),
            LibraryListResult(dbPath: db, defaultLibraryId: merged.libraryId, libraries: [first, merged]),
            LibraryListResult(dbPath: db, defaultLibraryId: "absent", libraries: [first]),
            LibraryListResult(dbPath: "/tmp/B/potags.sqlite", defaultLibraryId: nil, libraries: [first]),
            LibraryListResult(dbPath: "relative.db", defaultLibraryId: nil, libraries: [first])
        ] {
            #expect(throws: POTagsBackendError.self) {
                _ = try DaemonLibraryBinding(ping: ping, listing: listing)
            }
        }
    }

    @Test("Only daemon-generated cache paths may be used as grid previews")
    func previewPaths() {
        let name = "0123456789abcdef01234567.jpg"
        let folder = "/tmp/Album A"
        #expect(DaemonLibraryBinding.thumbnailPath(relativePath: "thumbs/\(name)", directory: folder) == "\(folder)/thumbs/\(name)")
        for path in [nil, "", "/thumbs/\(name)", "thumbs/../\(name)", "thumbs/0123.jpg", "thumbs/\(name).jpg", "original.jpg"] {
            #expect(DaemonLibraryBinding.thumbnailPath(relativePath: path, directory: folder) == nil)
        }
    }

    @Test("Persistent multiplexed UDS reuses one connection across calls and subscribes to events")
    func persistentReuseAndSubscribe() async throws {
        let server = try MockUnixRPCServer()
        defer { server.close() }
        server.start { fd, _ in
            defer { Darwin.close(fd) }
            var buf = Data()
            while let line = MockUnixRPCServer.readLine(from: fd, buffer: &buf) {
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let id = obj["id"] as? String,
                      let method = obj["method"] as? String else { continue }
                if method == "events.subscribe" {
                    MockUnixRPCServer.writeLine("{\"jsonrpc\":\"2.0\",\"id\":\"\(id)\",\"result\":{\"subscribed\":true}}", to: fd)
                } else {
                    MockUnixRPCServer.writeLine("{\"jsonrpc\":\"2.0\",\"id\":\"\(id)\",\"result\":{\"engine_version\":\"2.0\",\"contract_version\":\"1.0.0\",\"uptime_sec\":9,\"coreml_circuit_trips\":1}}", to: fd)
                }
            }
        }

        let client = UnixSocketRPCBackend(socketPath: server.socketPath, timeoutSeconds: 5.0)
        defer { client.closeTransport() }

        let p1 = try await client.systemPing()
        let sub = try await client.eventsSubscribe()
        let p2 = try await client.systemPing()
        #expect(p1.engineVersion == "2.0")
        #expect(p1.coremlCircuitTrips == 1)
        #expect(sub.subscribed == true)
        #expect(p2.uptimeSec == 9)
        #expect(server.acceptCount == 1)
    }

    @Test("Out-of-order concurrent replies demultiplex cleanly by JSON-RPC id")
    func outOfOrderMultiplexing() async throws {
        let server = try MockUnixRPCServer()
        defer { server.close() }
        server.start { fd, _ in
            defer { Darwin.close(fd) }
            var buf = Data()
            var heldPing: String?
            while let line = MockUnixRPCServer.readLine(from: fd, buffer: &buf) {
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let id = obj["id"] as? String,
                      let method = obj["method"] as? String else { continue }
                if method == "system.ping" && heldPing == nil {
                    heldPing = id
                    continue
                }
                if method == "events.subscribe" {
                    MockUnixRPCServer.writeLine("{\"jsonrpc\":\"2.0\",\"id\":\"\(id)\",\"result\":{\"subscribed\":true}}", to: fd)
                    if let firstId = heldPing {
                        MockUnixRPCServer.writeLine("{\"jsonrpc\":\"2.0\",\"id\":\"\(firstId)\",\"result\":{\"engine_version\":\"slow-ok\",\"contract_version\":\"1.0.0\",\"uptime_sec\":77}}", to: fd)
                        heldPing = nil
                    }
                }
            }
        }

        let client = UnixSocketRPCBackend(socketPath: server.socketPath, timeoutSeconds: 5.0)
        defer { client.closeTransport() }

        async let firstCall = client.systemPing()
        try await Task.sleep(for: .milliseconds(40))
        async let secondCall = client.eventsSubscribe()

        let (pingRes, subRes) = try await (firstCall, secondCall)
        #expect(pingRes.engineVersion == "slow-ok")
        #expect(pingRes.uptimeSec == 77)
        #expect(subRes.subscribed == true)
        #expect(server.acceptCount == 1)
    }

    @Test("Server-pushed notifications trigger handler without disturbing pending RPC calls")
    func serverPushNotifications() async throws {
        let server = try MockUnixRPCServer()
        defer { server.close() }
        server.start { fd, _ in
            defer { Darwin.close(fd) }
            var buf = Data()
            while let line = MockUnixRPCServer.readLine(from: fd, buffer: &buf) {
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let id = obj["id"] as? String else { continue }
                MockUnixRPCServer.writeLine("{\"jsonrpc\":\"2.0\",\"method\":\"events.jobs_changed\",\"params\":{\"library_id\":\"lib-push\"}}", to: fd)
                MockUnixRPCServer.writeLine("{\"jsonrpc\":\"2.0\",\"id\":\"\(id)\",\"result\":{\"subscribed\":true}}", to: fd)
            }
        }

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var payloads: [Data] = []
            func append(_ data: Data) { lock.lock(); payloads.append(data); lock.unlock() }
            func snapshot() -> [Data] { lock.lock(); defer { lock.unlock() }; return payloads }
        }
        let box = Box()
        let client = UnixSocketRPCBackend(socketPath: server.socketPath, timeoutSeconds: 5.0)
        defer { client.closeTransport() }
        client.setEventNotificationHandler { data in
            box.append(data)
        }

        let res = try await client.eventsSubscribe()
        #expect(res.subscribed == true)
        try await Task.sleep(for: .milliseconds(50))
        let received = box.snapshot()
        #expect(received.count == 1)
        let text = String(decoding: received[0], as: UTF8.self)
        #expect(text.contains("events.jobs_changed"))
        #expect(text.contains("lib-push"))
    }

    @Test("Task cancellation aborts promptly without waiting for 15s timeout")
    func taskCancellationPrompt() async throws {
        let server = try MockUnixRPCServer()
        defer { server.close() }
        server.start { fd, _ in
            var buf = Data()
            while MockUnixRPCServer.readLine(from: fd, buffer: &buf) != nil {}
            Darwin.close(fd)
        }

        let client = UnixSocketRPCBackend(socketPath: server.socketPath, timeoutSeconds: 15.0)
        defer { client.closeTransport() }

        let start = ContinuousClock.now
        let task = Task {
            try await client.systemPing()
        }
        try await Task.sleep(for: .milliseconds(60))
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            let elapsed = ContinuousClock.now - start
            #expect(elapsed < .seconds(2))
        }
    }

    @Test("Peer disconnect triggers transparent reconnect on the next call")
    func peerDisconnectReconnects() async throws {
        let server = try MockUnixRPCServer()
        defer { server.close() }
        server.start { fd, index in
            defer { Darwin.close(fd) }
            var buf = Data()
            if let line = MockUnixRPCServer.readLine(from: fd, buffer: &buf),
               let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
               let id = obj["id"] as? String {
                MockUnixRPCServer.writeLine("{\"jsonrpc\":\"2.0\",\"id\":\"\(id)\",\"result\":{\"engine_version\":\"conn-\(index)\",\"contract_version\":\"1.0.0\",\"uptime_sec\":\(index)}}", to: fd)
            }
            // Close immediately after first response on connection 1 to force reconnect on next call
        }

        let client = UnixSocketRPCBackend(socketPath: server.socketPath, timeoutSeconds: 5.0)
        defer { client.closeTransport() }

        let first = try await client.systemPing()
        #expect(first.engineVersion == "conn-1")
        try await Task.sleep(for: .milliseconds(40))

        let second = try await client.systemPing()
        #expect(second.engineVersion == "conn-2")
        #expect(server.acceptCount == 2)
    }
}
