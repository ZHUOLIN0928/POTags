import Foundation
import POTagsCore

/// 管理当前绑定资源库的 `potagsd` 子进程生命周期：
/// - 每个资源库目录独立 `--db <dbDir>/potags.sqlite --socket /tmp/potagsd-<8位哈希>.sock`；
/// - 切库/新建/退出时先优雅终止旧子进程，再拉起新进程；
/// - 将 `stdout/stderr` 持久重定向至 `<dbDir>/potagsd.log`，彻底杜绝静默吞错。
@MainActor
public final class DaemonProcessController {
    #if DEBUG
    private static var devReleaseBinaryPath: String {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(".dev/cargo-target/release/potagsd").path
    }
    private static var devDebugBinaryPath: String {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(".dev/cargo-target/debug/potagsd").path
    }
    #endif

    private var managedProcess: Process?
    private var logFileHandle: FileHandle?
    private var intentionalStopPIDs: Set<Int32> = []
    public var onUnexpectedTermination: (@MainActor @Sendable (Int32) -> Void)?
    public private(set) var boundDbDir: String?
    public private(set) var boundSocketPath: String?
    public private(set) var boundLogPath: String?

    public init() {}

    public var isManagedProcessRunning: Bool {
        managedProcess?.isRunning == true
    }

    public var managedPID: Int32? {
        guard let proc = managedProcess, proc.isRunning else { return nil }
        return proc.processIdentifier
    }

    /// 定位可用的 `potagsd` 二进制（优先 Bundle 内置与环境变量；DEBUG 下回退开发工作区构建产物）
    public static func resolveDaemonBinaryPath() -> String? {
        let fm = FileManager.default
        if let bundled = Bundle.main.url(forResource: "potagsd", withExtension: nil)?.path,
           fm.isExecutableFile(atPath: bundled) {
            return bundled
        }
        if let env = ProcessInfo.processInfo.environment["POTAGS_DAEMON_BIN"],
           !env.isEmpty,
           fm.isExecutableFile(atPath: env) {
            return env
        }
        #if DEBUG
        let externalDevRelease = "/Volumes/ZHUOLIN/Project/POTags/POTags-v2/code/.dev/cargo-target/release/potagsd"
        let externalDevDebug = "/Volumes/ZHUOLIN/Project/POTags/POTags-v2/code/.dev/cargo-target/debug/potagsd"
        for cand in [devReleaseBinaryPath, devDebugBinaryPath, externalDevRelease, externalDevDebug] {
            if fm.isExecutableFile(atPath: cand) {
                return cand
            }
        }
        #endif
        return nil
    }

    /// 同步优雅终止托管的 `potagsd`（仅用于 `applicationWillTerminate` 等同步收尾路径）
    public func terminateManagedDaemon() {
        let proc = managedProcess
        let oldSocket = boundSocketPath
        managedProcess = nil
        boundDbDir = nil
        boundSocketPath = nil
        if let handle = logFileHandle {
            try? handle.close()
            logFileHandle = nil
        }

        guard let proc else { return }
        if proc.isRunning {
            intentionalStopPIDs.insert(proc.processIdentifier)
            proc.terminate()
            let deadline = Date().addingTimeInterval(1.2)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        if let oldSocket, FileManager.default.fileExists(atPath: oldSocket) {
            try? FileManager.default.removeItem(atPath: oldSocket)
        }
    }

    /// 异步优雅终止托管的 `potagsd`（脱离 `@MainActor` 等待退出，绝不卡死主线程）
    public func terminateManagedDaemonAsync() async {
        let proc = managedProcess
        let oldSocket = boundSocketPath
        managedProcess = nil
        boundDbDir = nil
        boundSocketPath = nil
        if let handle = logFileHandle {
            try? handle.close()
            logFileHandle = nil
        }

        if let proc, proc.isRunning {
            let pid = proc.processIdentifier
            intentionalStopPIDs.insert(pid)
            proc.terminate()
            await Task.detached(priority: .utility) {
                let deadline = Date().addingTimeInterval(1.2)
                while proc.isRunning && Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(40))
                }
                if proc.isRunning {
                    kill(pid, SIGKILL)
                }
            }.value
        }
        if let oldSocket, FileManager.default.fileExists(atPath: oldSocket) {
            try? FileManager.default.removeItem(atPath: oldSocket)
        }
    }

    /// 异步拉起指定资源库目录的 `potagsd`（清理旧进程不阻塞 `@MainActor`）
    public func launchDaemonAsync(
        dbDir rawDbDir: String,
        modelDir: String,
        extraEnv: [String: String] = [:]
    ) async -> Result<(socketPath: String, dbPath: String, logPath: String), POTagsBackendError> {
        guard let prepared = prepareLaunchPaths(rawDbDir: rawDbDir) else {
            return prepareLaunchFailure(rawDbDir: rawDbDir)
        }
        await terminateManagedDaemonAsync()
        return spawnDaemonProcess(prepared: prepared, modelDir: modelDir, extraEnv: extraEnv)
    }

    /// 为指定资源库目录拉起独立 `potagsd` 实例并重定向 stderr/stdout 到 `<dbDir>/potagsd.log`
    public func launchDaemon(
        dbDir rawDbDir: String,
        modelDir: String,
        extraEnv: [String: String] = [:]
    ) -> Result<(socketPath: String, dbPath: String, logPath: String), POTagsBackendError> {
        guard let prepared = prepareLaunchPaths(rawDbDir: rawDbDir) else {
            return prepareLaunchFailure(rawDbDir: rawDbDir)
        }
        terminateManagedDaemon()
        return spawnDaemonProcess(prepared: prepared, modelDir: modelDir, extraEnv: extraEnv)
    }

    private func prepareLaunchPaths(rawDbDir: String) -> (stdDbDir: String, binaryPath: String)? {
        let stdDbDir = POTagsDaemonPaths.standardizeDirectory(rawDbDir)
        guard !stdDbDir.isEmpty, let binaryPath = Self.resolveDaemonBinaryPath() else { return nil }
        return (stdDbDir, binaryPath)
    }

    private func prepareLaunchFailure(rawDbDir: String) -> Result<(socketPath: String, dbPath: String, logPath: String), POTagsBackendError> {
        let stdDbDir = POTagsDaemonPaths.standardizeDirectory(rawDbDir)
        if stdDbDir.isEmpty {
            return .failure(.invalidState("资源库目录为空，无法启动本地引擎"))
        }
        return .failure(.invalidState("未找到可执行的 potagsd 服务程序"))
    }

    private func spawnDaemonProcess(
        prepared: (stdDbDir: String, binaryPath: String),
        modelDir: String,
        extraEnv: [String: String]
    ) -> Result<(socketPath: String, dbPath: String, logPath: String), POTagsBackendError> {
        let stdDbDir = prepared.stdDbDir
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: stdDbDir, withIntermediateDirectories: true)
        } catch {
            return .failure(.invalidState("无法创建资源库目录：\(error.localizedDescription)"))
        }

        let dbPath = POTagsDaemonPaths.databaseFilePath(forDbDir: stdDbDir)
        let socketPath = POTagsDaemonPaths.socketPath(forDbDir: stdDbDir)
        let logPath = POTagsDaemonPaths.logFilePath(forDbDir: stdDbDir)

        let socketParent = URL(fileURLWithPath: socketPath).deletingLastPathComponent().path
        try? fm.createDirectory(atPath: socketParent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: socketPath) {
            try? fm.removeItem(atPath: socketPath)
        }

        if !fm.fileExists(atPath: logPath) {
            fm.createFile(atPath: logPath, contents: nil)
        }
        let handle = FileHandle(forWritingAtPath: logPath)
        if let handle {
            _ = try? handle.seekToEnd()
            let banner = "\n=== [\(ISO8601DateFormatter().string(from: Date()))] launch potagsd --db \(dbPath) --socket \(socketPath) ===\n"
            try? handle.write(contentsOf: Data(banner.utf8))
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: prepared.binaryPath)
        process.arguments = ["--db", dbPath, "--socket", socketPath]

        var env = ProcessInfo.processInfo.environment
        env["POTAGS_DB"] = dbPath
        env["POTAGS_SOCKET"] = socketPath
        env["POTAGS_MODEL_DIR"] = modelDir
        env["ORT_CACHE_DIR"] = "\(modelDir)/ort-cache"
        for (k, v) in extraEnv {
            env[k] = v
        }
        if env["POTAGS_IDLE_THRESHOLD_SECS"] == nil {
            env["POTAGS_IDLE_THRESHOLD_SECS"] = "30"
        }
        process.environment = env

        process.standardInput = FileHandle.nullDevice
        if let handle {
            process.standardOutput = handle
            process.standardError = handle
        }
        process.terminationHandler = { [weak self] terminated in
            let pid = terminated.processIdentifier
            let status = terminated.terminationStatus
            Task { @MainActor [weak self] in
                self?.handleProcessTermination(pid: pid, status: status)
            }
        }

        do {
            try process.run()
            self.managedProcess = process
            self.logFileHandle = handle
            self.boundDbDir = stdDbDir
            self.boundSocketPath = socketPath
            self.boundLogPath = logPath
            return .success((socketPath, dbPath, logPath))
        } catch {
            process.terminationHandler = nil
            if let handle {
                try? handle.close()
            }
            return .failure(.invalidState("启动 potagsd 失败：\(error.localizedDescription)"))
        }
    }

    private func handleProcessTermination(pid: Int32, status: Int32) {
        if intentionalStopPIDs.remove(pid) != nil {
            return
        }
        if managedProcess?.processIdentifier == pid {
            managedProcess = nil
            if let handle = logFileHandle {
                try? handle.close()
                logFileHandle = nil
            }
        }
        onUnexpectedTermination?(status)
    }
}
