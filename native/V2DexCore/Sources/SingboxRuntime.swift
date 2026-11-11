import Darwin
import Foundation

public final class SingboxRuntime: @unchecked Sendable {
    public static let shared = SingboxRuntime()
    private static let environmentBinaryKey = "V2DEX_SINGBOX_PATH"
    private static let xrayEnvironmentBinaryKey = "V2DEX_XRAY_PATH"
    private static let sourceRepoBinaryPath: String = {
        let sourceFileURL = URL(fileURLWithPath: #filePath)
        let repoRootURL = sourceFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return repoRootURL.appendingPathComponent(".local/bin/sing-box").path
    }()

    private let fileManager = FileManager.default
    private let stateQueue = DispatchQueue(label: "V2DexCore.SingboxRuntime")
    private var process: Process?
    private var binaryPath: String?
    private var activeConfigPath: String?
    private var lastError: String?
    private var lastConnectedAt: Date?
    private var connecting = false
    private var mode: TunnelMode = .full
    private var backend: RuntimeBackend = .systemProxy
    private var runtimeName = "sing-box"
    private var outputLog: [String] = []
    private var elevatedPID: Int32?
    private var elevatedLogPath: String?
    private var xrayLogPath: String?
    private var stopping = false
    private var activeProxyPort = SingboxConfigBuilder.localProxyPort
    private var proxiedAppBundleIDs: [String] = []
    private var unsupportedPerAppBundleIDs: [String] = []
    private var proxyController = MacSystemProxyController()

    private init() {}

    public func resolveBinaryPath(explicitPath: String? = nil) -> String? {
        let resourcePath = Bundle.main.resourcePath.map { "\($0)/sing-box" }
        let executableSiblingPath = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("sing-box")
            .path
        let localRepoBinary = fileManager.currentDirectoryPath + "/.local/bin/sing-box"
        let candidates = [
            explicitPath,
            ProcessInfo.processInfo.environment[Self.environmentBinaryKey],
            executableSiblingPath,
            Bundle.main.path(forResource: "sing-box", ofType: nil),
            resourcePath,
            Self.sourceRepoBinaryPath,
            localRepoBinary,
            "/opt/homebrew/bin/sing-box",
            "/usr/local/bin/sing-box"
        ].compactMap { $0 }

        for path in candidates where fileManager.isExecutableFile(atPath: path) {
            return path
        }

        return nil
    }

    public func resolveXrayBinaryPath(explicitPath: String? = nil) -> String? {
        let resourcePath = Bundle.main.resourcePath.map { "\($0)/xray" }
        let executableSiblingPath = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("xray")
            .path
        let localRepoBinary = fileManager.currentDirectoryPath + "/.local/bin/xray"
        let candidates = [
            explicitPath,
            ProcessInfo.processInfo.environment[Self.xrayEnvironmentBinaryKey],
            executableSiblingPath,
            Bundle.main.path(forResource: "xray", ofType: nil),
            resourcePath,
            localRepoBinary,
            "/opt/homebrew/bin/xray",
            "/usr/local/bin/xray"
        ].compactMap { $0 }

        for path in candidates where fileManager.isExecutableFile(atPath: path) {
            return path
        }

        return nil
    }

    public func start(
        configData: Data,
        mode: TunnelMode,
        appRules: [AppRouteRule] = [],
        binaryPath explicitBinaryPath: String? = nil,
        manageSystemProxy: Bool = true
    ) throws -> TunnelStatusSnapshot {
        guard let resolvedBinaryPath = resolveBinaryPath(explicitPath: explicitBinaryPath) else {
            throw SingboxRuntimeError.binaryNotFound(environmentKey: Self.environmentBinaryKey)
        }

        try stopIfNeeded(cleanupStaleProcesses: false)

        let configPath = try writeConfig(configData)
        let usesElevatedTun = configContainsTunInbound(configData)
        let elevatedLogPath = privateRuntimeDirectory
            .appendingPathComponent("v2dex-sing-box-\(UUID().uuidString).log")
            .path

        stateQueue.sync {
            self.connecting = true
            self.stopping = false
            self.mode = mode
            self.runtimeName = "sing-box"
            self.lastError = nil
            self.binaryPath = resolvedBinaryPath
            self.activeConfigPath = configPath
            self.activeProxyPort = SingboxConfigBuilder.localProxyPort
            self.elevatedLogPath = usesElevatedTun ? elevatedLogPath : nil
            self.xrayLogPath = nil
            self.proxiedAppBundleIDs = []
            self.unsupportedPerAppBundleIDs = []
        }

        if usesElevatedTun {
            do {
                let pid = try launchElevatedSingbox(
                    binaryPath: resolvedBinaryPath,
                    configPath: configPath,
                    logPath: elevatedLogPath
                )
                stateQueue.sync {
                    self.elevatedPID = pid
                }
                try waitForProxyReady(elevatedPID: pid, logPath: elevatedLogPath)
                if manageSystemProxy {
                    try enableManagedSystemProxyIfNeeded(mode: mode)
                }
                stateQueue.sync {
                    self.process = nil
                    self.elevatedPID = pid
                    self.connecting = false
                    self.lastConnectedAt = Date()
                    self.backend = mode == .full ? (manageSystemProxy ? .systemProxy : .appProxy) : .appProxy
                }
                return statusSnapshot()
            } catch {
                try? killElevatedSingbox()
                var cleanupErrors: [String] = []
                cleanupManagedSystemProxySettings(errors: &cleanupErrors)
                stateQueue.sync {
                    self.connecting = false
                    self.elevatedPID = nil
                    self.elevatedLogPath = nil
                    self.lastError = ([error.localizedDescription] + cleanupErrors).joined(separator: "\n")
                }
                throw error
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolvedBinaryPath)
        process.arguments = ["run", "-c", configPath]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let outputHandler: (FileHandle) -> Void = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else {
                return
            }
            self?.appendOutput(line)
        }

        stdout.fileHandleForReading.readabilityHandler = outputHandler
        stderr.fileHandleForReading.readabilityHandler = outputHandler

        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            var cleanupErrors: [String] = []
            cleanupManagedSystemProxySettings(errors: &cleanupErrors)
            stateQueue.sync {
                self.process = nil
                self.connecting = false
                if process.terminationStatus != 0 {
                    let message = "\(self.runtimeName) exited with code \(process.terminationStatus)"
                    self.lastError = ([message] + cleanupErrors).joined(separator: "\n")
                } else if !cleanupErrors.isEmpty {
                    self.lastError = cleanupErrors.joined(separator: "\n")
                }
            }
        }

        do {
            try process.run()
            try waitForProxyReady(process: process)
            if manageSystemProxy {
                try enableManagedSystemProxyIfNeeded(mode: mode)
            }
            stateQueue.sync {
                self.proxiedAppBundleIDs = []
                self.unsupportedPerAppBundleIDs = []
            }
            stateQueue.sync {
                self.process = process
                self.connecting = false
                self.lastConnectedAt = Date()
                self.backend = mode == .full ? (manageSystemProxy ? .systemProxy : .appProxy) : .appProxy
            }
            return statusSnapshot()
        } catch {
            process.terminate()
            var cleanupErrors: [String] = []
            cleanupManagedSystemProxySettings(errors: &cleanupErrors)
            stateQueue.sync {
                self.connecting = false
                self.proxiedAppBundleIDs = []
                self.lastError = ([error.localizedDescription] + cleanupErrors).joined(separator: "\n")
            }
            throw error
        }
    }

    public func startXray(
        configData: Data,
        mode: TunnelMode,
        socksOnlySystemProxy: Bool = false,
        binaryPath explicitBinaryPath: String? = nil
    ) throws -> TunnelStatusSnapshot {
        guard let resolvedBinaryPath = resolveXrayBinaryPath(explicitPath: explicitBinaryPath) else {
            throw SingboxRuntimeError.binaryNotFound(environmentKey: Self.xrayEnvironmentBinaryKey)
        }

        try stopIfNeeded(cleanupStaleProcesses: false)

        let configPath = try writeConfig(configData, runtimeName: "xray")
        stateQueue.sync {
            self.connecting = true
            self.stopping = false
            self.mode = mode
            self.runtimeName = "xray"
            self.lastError = nil
            self.binaryPath = resolvedBinaryPath
            self.activeConfigPath = configPath
            self.activeProxyPort = XrayConfigBuilder.localSocksProxyPort
            self.elevatedLogPath = nil
            self.xrayLogPath = nil
            self.elevatedPID = nil
            self.proxiedAppBundleIDs = []
            self.unsupportedPerAppBundleIDs = []
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolvedBinaryPath)
        process.arguments = ["run", "-config", configPath]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let outputHandler: (FileHandle) -> Void = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else {
                return
            }
            self?.appendOutput(line)
        }

        stdout.fileHandleForReading.readabilityHandler = outputHandler
        stderr.fileHandleForReading.readabilityHandler = outputHandler

        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            var cleanupErrors: [String] = []
            cleanupManagedSystemProxySettings(errors: &cleanupErrors)
            stateQueue.sync {
                self.process = nil
                self.connecting = false
                if process.terminationStatus != 0 {
                    let message = "xray exited with code \(process.terminationStatus)"
                    self.lastError = ([message] + cleanupErrors).joined(separator: "\n")
                } else if !cleanupErrors.isEmpty {
                    self.lastError = cleanupErrors.joined(separator: "\n")
                }
            }
        }

        do {
            try process.run()
            try waitForProxyReady(process: process)
            try enableManagedSystemProxyIfNeeded(
                mode: mode,
                splitPorts: true,
                socksOnly: socksOnlySystemProxy
            )
            stateQueue.sync {
                self.proxiedAppBundleIDs = []
                self.unsupportedPerAppBundleIDs = []
                self.process = process
                self.connecting = false
                self.lastConnectedAt = Date()
                self.backend = .systemProxy
            }
            return statusSnapshot()
        } catch {
            process.terminate()
            var cleanupErrors: [String] = []
            cleanupManagedSystemProxySettings(errors: &cleanupErrors)
            stateQueue.sync {
                self.connecting = false
                self.proxiedAppBundleIDs = []
                self.lastError = ([error.localizedDescription] + cleanupErrors).joined(separator: "\n")
            }
            throw error
        }
    }

    public func startXrayBackedTun(
        xrayConfigData: Data,
        tunConfigData: Data,
        mode: TunnelMode,
        localSocksPort: Int = XrayConfigBuilder.localSocksProxyPort,
        xrayBinaryPath explicitXrayBinaryPath: String? = nil,
        singboxBinaryPath explicitSingboxBinaryPath: String? = nil
    ) throws -> TunnelStatusSnapshot {
        guard let resolvedXrayBinaryPath = resolveXrayBinaryPath(explicitPath: explicitXrayBinaryPath) else {
            throw SingboxRuntimeError.binaryNotFound(environmentKey: Self.xrayEnvironmentBinaryKey)
        }
        guard let resolvedSingboxBinaryPath = resolveBinaryPath(explicitPath: explicitSingboxBinaryPath) else {
            throw SingboxRuntimeError.binaryNotFound(environmentKey: Self.environmentBinaryKey)
        }

        try stopIfNeeded(cleanupStaleProcesses: false)

        let xrayConfigPath = try writeConfig(xrayConfigData, runtimeName: "xray")
        let tunConfigPath = try writeConfig(tunConfigData)
        let elevatedLogPath = privateRuntimeDirectory
            .appendingPathComponent("v2dex-sing-box-\(UUID().uuidString).log")
            .path
        let xrayLogPath = privateRuntimeDirectory
            .appendingPathComponent("v2dex-xray-\(UUID().uuidString).log")
            .path
        fileManager.createFile(atPath: xrayLogPath, contents: nil)

        stateQueue.sync {
            self.connecting = true
            self.stopping = false
            self.mode = mode
            self.runtimeName = "xray+sing-box"
            self.lastError = nil
            self.binaryPath = resolvedXrayBinaryPath
            self.activeConfigPath = xrayConfigPath
            self.activeProxyPort = localSocksPort
            self.elevatedLogPath = elevatedLogPath
            self.xrayLogPath = xrayLogPath
            self.elevatedPID = nil
            self.proxiedAppBundleIDs = []
            self.unsupportedPerAppBundleIDs = []
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolvedXrayBinaryPath)
        process.arguments = ["run", "-config", xrayConfigPath]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let outputHandler: (FileHandle) -> Void = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else {
                return
            }
            self?.appendOutput(line)
            self?.appendLogData(data, to: xrayLogPath)
        }

        stdout.fileHandleForReading.readabilityHandler = outputHandler
        stderr.fileHandleForReading.readabilityHandler = outputHandler

        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            let intentionalStop = stateQueue.sync { self.stopping }
            var cleanupErrors: [String] = []
            if !intentionalStop {
                do {
                    try killElevatedSingbox()
                } catch {
                    cleanupErrors.append(error.localizedDescription)
                }
            }
            cleanupManagedSystemProxySettings(errors: &cleanupErrors)
            stateQueue.sync {
                self.process = nil
                if !intentionalStop {
                    self.elevatedPID = nil
                    self.elevatedLogPath = nil
                }
                self.connecting = false
                if process.terminationStatus != 0 {
                    let logTail = self.readLogTail(path: xrayLogPath, lineLimit: 30)
                    let message = "xray exited with code \(process.terminationStatus)"
                    self.lastError = ([message] + cleanupErrors).joined(separator: "\n")
                    if !logTail.isEmpty {
                        self.lastError = ([message, logTail] + cleanupErrors).joined(separator: "\n")
                    }
                } else if !cleanupErrors.isEmpty {
                    self.lastError = cleanupErrors.joined(separator: "\n")
                }
            }
        }

        do {
            try process.run()
            try waitForProxyReady(process: process, port: localSocksPort)
            stateQueue.sync {
                self.process = process
            }
            let pid = try launchElevatedSingbox(
                binaryPath: resolvedSingboxBinaryPath,
                configPath: tunConfigPath,
                logPath: elevatedLogPath
            )
            stateQueue.sync {
                self.process = process
                self.elevatedPID = pid
            }
            try waitForElevatedRuntimeAlive(elevatedPID: pid, logPath: elevatedLogPath)
            guard process.isRunning else {
                let logTail = readLogTail(path: xrayLogPath, lineLimit: 30)
                try? killElevatedSingbox()
                throw SingboxRuntimeError.proxyStartupFailed(
                    reason: logTail.isEmpty ? "xray exited after TUN mode started." : logTail
                )
            }
            try waitForProxiedHTTPReady(
                process: process,
                elevatedPID: pid,
                proxyPort: localSocksPort,
                url: "https://www.gstatic.com/generate_204"
            )
            stateQueue.sync {
                self.connecting = false
                self.lastConnectedAt = Date()
                self.backend = .appProxy
            }
            return statusSnapshot()
        } catch {
            process.terminate()
            try? killElevatedSingbox()
            var cleanupErrors: [String] = []
            cleanupManagedSystemProxySettings(errors: &cleanupErrors)
            stateQueue.sync {
                self.connecting = false
                self.process = nil
                self.elevatedPID = nil
                self.elevatedLogPath = nil
                self.xrayLogPath = nil
                self.proxiedAppBundleIDs = []
                self.lastError = ([error.localizedDescription] + cleanupErrors).joined(separator: "\n")
            }
            throw error
        }
    }

    public func stopIfNeeded() throws {
        try stopIfNeeded(cleanupStaleProcesses: false)
    }

    @discardableResult
    public func enableRouterSocksProxy(port: Int) throws -> String {
        try stopIfNeeded(cleanupStaleProcesses: false)
        let routerHost = try proxyController.enableRouterSocksProxySettings(port: port)
        stateQueue.sync {
            self.process = nil
            self.elevatedPID = nil
            self.elevatedLogPath = nil
            self.xrayLogPath = nil
            self.connecting = false
            self.mode = .full
            self.backend = .systemProxy
            self.lastError = nil
            self.lastConnectedAt = Date()
            self.proxiedAppBundleIDs = []
            self.unsupportedPerAppBundleIDs = []
        }
        return routerHost
    }

    public func disableRouterSocksProxy() throws {
        var cleanupErrors: [String] = []
        cleanupManagedSystemProxySettings(errors: &cleanupErrors)
        do {
            try proxyController.disableRouterSocksProxySettings()
        } catch {
            cleanupErrors.append(error.localizedDescription)
        }
        stateQueue.sync {
            self.process = nil
            self.elevatedPID = nil
            self.elevatedLogPath = nil
            self.connecting = false
            self.proxiedAppBundleIDs = []
            self.unsupportedPerAppBundleIDs = []
        }
        if !cleanupErrors.isEmpty {
            throw SingboxRuntimeError.cleanupFailed(reason: cleanupErrors.joined(separator: "\n"))
        }
    }

    private func stopIfNeeded(cleanupStaleProcesses: Bool) throws {
        let (process, elevatedPID, storedBinaryPath) = stateQueue.sync {
            self.stopping = true
            return (self.process, self.elevatedPID, self.binaryPath)
        }
        let resolvedBinaryPath = storedBinaryPath ?? resolveBinaryPath()
        var cleanupErrors: [String] = []

        guard let process else {
            if elevatedPID != nil {
                do {
                    try killElevatedSingbox()
                } catch {
                    cleanupErrors.append(error.localizedDescription)
                }
            }
            stateQueue.sync {
                self.elevatedPID = nil
            }
            cleanupManagedSystemProxySettings(errors: &cleanupErrors)
            if cleanupStaleProcesses, let resolvedBinaryPath {
                do {
                    try cleanupStaleSingboxProcesses(binaryPath: resolvedBinaryPath)
                } catch {
                    cleanupErrors.append(error.localizedDescription)
                }
            }
            stateQueue.sync {
                self.proxiedAppBundleIDs = []
                self.elevatedPID = nil
                self.elevatedLogPath = nil
                self.xrayLogPath = nil
                self.stopping = false
            }
            if !cleanupErrors.isEmpty {
                throw SingboxRuntimeError.cleanupFailed(reason: cleanupErrors.joined(separator: "\n"))
            }
            return
        }

        process.terminate()
        if let elevatedPID {
            do {
                try killElevatedSingbox(pid: elevatedPID)
            } catch {
                cleanupErrors.append(error.localizedDescription)
            }
        }
        cleanupManagedSystemProxySettings(errors: &cleanupErrors)
        if cleanupStaleProcesses, let resolvedBinaryPath {
            do {
                try cleanupStaleSingboxProcesses(binaryPath: resolvedBinaryPath)
            } catch {
                cleanupErrors.append(error.localizedDescription)
            }
        }
        stateQueue.sync {
            self.process = nil
            self.elevatedPID = nil
            self.elevatedLogPath = nil
            self.xrayLogPath = nil
            self.connecting = false
            self.stopping = false
            self.proxiedAppBundleIDs = []
            self.unsupportedPerAppBundleIDs = []
        }
        if !cleanupErrors.isEmpty {
            throw SingboxRuntimeError.cleanupFailed(reason: cleanupErrors.joined(separator: "\n"))
        }
    }

    private func cleanupManagedSystemProxySettings(errors cleanupErrors: inout [String]) {
        do {
            try proxyController.disableV2DexProxySettings()
        } catch {
            cleanupErrors.append(error.localizedDescription)
            do {
                try proxyController.forceDisableAllProxies()
            } catch {
                cleanupErrors.append(error.localizedDescription)
            }
        }
    }

    private func enableManagedSystemProxyIfNeeded(mode: TunnelMode) throws {
        try enableManagedSystemProxyIfNeeded(mode: mode, splitPorts: false, socksOnly: false)
    }

    private func enableManagedSystemProxyIfNeeded(mode: TunnelMode, splitPorts: Bool, socksOnly: Bool) throws {
        guard mode == .full else { return }
        if socksOnly {
            try proxyController.enableV2DexSocksOnlyProxySettings(
                host: SingboxConfigBuilder.loopbackProxyHost,
                socksPort: XrayConfigBuilder.localSocksProxyPort
            )
        } else if splitPorts {
            try proxyController.enableV2DexProxySettings(
                host: SingboxConfigBuilder.loopbackProxyHost,
                httpPort: XrayConfigBuilder.localHTTPProxyPort,
                socksPort: XrayConfigBuilder.localSocksProxyPort
            )
        } else {
            try proxyController.enableV2DexProxySettings(
                host: SingboxConfigBuilder.loopbackProxyHost,
                port: SingboxConfigBuilder.localProxyPort
            )
        }
    }

    public func statusSnapshot() -> TunnelStatusSnapshot {
        stateQueue.sync {
            let runtimeAlive = process?.isRunning == true || elevatedPID.map(isPIDRunning(_:)) == true
            let proxyReachable = runtimeAlive && isLocalProxyReachable(port: activeProxyPort)
            return TunnelStatusSnapshot(
                connected: proxyReachable,
                connecting: connecting,
                mode: mode,
                backend: backend,
                lastError: lastError,
                lastConnectedAt: lastConnectedAt,
                binaryPath: binaryPath,
                activeConfigPath: activeConfigPath,
                proxyHost: SingboxConfigBuilder.localProxyHost,
                proxyPort: activeProxyPort
            )
        }
    }

    public func recentOutput(limit: Int = 80) -> [String] {
        stateQueue.sync {
            Array(outputLog.suffix(limit))
        }
    }

    private func writeConfig(_ data: Data, runtimeName: String = "sing-box") throws -> String {
        try fileManager.createDirectory(at: privateRuntimeDirectory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: privateRuntimeDirectory.path)
        let directory = privateRuntimeDirectory.appendingPathComponent("v2dex-runtime", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let configURL = directory.appendingPathComponent("\(runtimeName)-\(UUID().uuidString).json")
        try data.write(to: configURL, options: .atomic)
        return configURL.path
    }

    private var privateRuntimeDirectory: URL {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("V2Dex/Runtime", isDirectory: true)
    }

    private func appendOutput(_ string: String) {
        stateQueue.sync {
            outputLog.append(contentsOf: string.split(separator: "\n").map(String.init))
            if outputLog.count > 500 {
                outputLog.removeFirst(outputLog.count - 500)
            }
        }
    }

    private func appendLogData(_ data: Data, to path: String) {
        guard let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) else {
            return
        }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            return
        }
    }

    private func configContainsTunInbound(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let inbounds = object["inbounds"] as? [[String: Any]] else {
            return false
        }

        return inbounds.contains { inbound in
            (inbound["type"] as? String) == "tun"
        }
    }

    private func launchElevatedSingbox(binaryPath: String, configPath: String, logPath: String) throws -> Int32 {
        if !TunnelHelperClient.isInstalled,
           let installer = Bundle.main.path(forResource: "install_macos_tunnel_helper", ofType: "py"),
           let daemon = Bundle.main.path(forResource: "tunnel_daemon", ofType: "py") {
            let command = [
                "/usr/bin/python3", shellQuote(installer),
                "--user-uid", String(getuid()),
                "--temp-root", shellQuote(privateRuntimeDirectory.path),
                "--daemon-source", shellQuote(daemon),
                "--sing-box-source", shellQuote(binaryPath)
            ].joined(separator: " ")
            _ = try runAdministratorShell(command)
            for _ in 0..<40 where !FileManager.default.fileExists(atPath: TunnelHelperClient.socketPath) {
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        if TunnelHelperClient.isInstalled {
            return try TunnelHelperClient.start(configPath: configPath, logPath: logPath)
        }
        let stalePIDs = staleSingboxPIDs(binaryPath: binaryPath)
        var commands: [String] = []
        if !stalePIDs.isEmpty {
            let pidList = stalePIDs.map(String.init).joined(separator: " ")
            commands.append("kill -TERM \(pidList) 2>/dev/null || true")
            commands.append("sleep 0.5")
            commands.append("kill -KILL \(pidList) 2>/dev/null || true")
        }

        commands.append([
            shellQuote(binaryPath),
            "run",
            "-c",
            shellQuote(configPath),
            "</dev/null",
            ">",
            shellQuote(logPath),
            "2>&1",
            "&",
            "echo $!"
        ].joined(separator: " "))

        let command = commands.joined(separator: "; ")
        let output = try runAdministratorShell(command)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let pid = Int32(output.split(separator: "\n").last ?? "") else {
            throw SingboxRuntimeError.proxyStartupFailed(reason: "Could not parse elevated sing-box PID: \(output)")
        }

        return pid
    }

    private func killElevatedSingbox(pid explicitPID: Int32? = nil) throws {
        guard let pid = explicitPID ?? stateQueue.sync(execute: { self.elevatedPID }) else {
            return
        }

        if TunnelHelperClient.isInstalled {
            try TunnelHelperClient.stop(pid: pid)
            return
        }

        if isPIDRunning(pid) {
            _ = try? runAdministratorShell("kill -TERM \(pid)")
            Thread.sleep(forTimeInterval: 0.5)
        }

        if isPIDRunning(pid) {
            _ = try runAdministratorShell("kill -KILL \(pid)")
        }
    }

    private func cleanupStaleSingboxProcesses(binaryPath: String) throws {
        let pids = staleSingboxPIDs(binaryPath: binaryPath)
        guard !pids.isEmpty else {
            return
        }

        let pidList = pids.map(String.init).joined(separator: " ")
        _ = try? runAdministratorShell("kill -TERM \(pidList)")
        Thread.sleep(forTimeInterval: 0.5)

        let survivors = pids.filter { isPIDRunning($0) }
        guard !survivors.isEmpty else {
            return
        }

        let survivorList = survivors.map(String.init).joined(separator: " ")
        _ = try runAdministratorShell("kill -KILL \(survivorList)")
    }

    private func staleSingboxPIDs(binaryPath: String) -> [Int32] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,command="]

        let stdout = Pipe()
        process.standardOutput = stdout

        do {
            try process.run()
        } catch {
            return []
        }

        let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            return []
        }

        let currentElevatedPID = stateQueue.sync { self.elevatedPID }
        let currentProcessPID = stateQueue.sync { self.process?.processIdentifier }
        let output = String(decoding: outputData, as: UTF8.self)

        return output.split(separator: "\n").compactMap { line -> Int32? in
            let trimmed = String(line).trimmingCharacters(in: .whitespaces)
            guard let separatorIndex = trimmed.firstIndex(where: { $0.isWhitespace }) else {
                return nil
            }

            let pidText = trimmed[..<separatorIndex]
            let command = trimmed[separatorIndex...].trimmingCharacters(in: .whitespaces)
            guard let pid = Int32(pidText),
                  pid != currentElevatedPID,
                  pid != currentProcessPID,
                  command.contains(binaryPath),
                  command.contains("/v2dex-runtime/sing-box-") else {
                return nil
            }

            return pid
        }
    }

    private func runAdministratorShell(_ command: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e",
            "do shell script \"\(appleScriptEscaped(command))\" with administrator privileges"
        ]

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        process.waitUntilExit()

        let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let errorOutput = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard process.terminationStatus == 0 else {
            throw SingboxRuntimeError.elevatedCommandFailed(reason: errorOutput.isEmpty ? output : errorOutput)
        }

        return output
    }

    private func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private func appleScriptEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func waitForProxyReady(
        process: Process,
        timeout: TimeInterval = 6,
        port: Int = SingboxConfigBuilder.localProxyPort
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            if process.isRunning == false {
                let logTail = recentOutput(limit: 20).joined(separator: "\n")
                throw SingboxRuntimeError.proxyStartupFailed(
                    reason: logTail.isEmpty ? "sing-box exited before opening the local proxy port." : logTail
                )
            }

            if isLocalProxyReachable(port: port) {
                return
            }

            Thread.sleep(forTimeInterval: 0.2)
        }

        let logTail = recentOutput(limit: 20).joined(separator: "\n")
        throw SingboxRuntimeError.proxyStartupFailed(
            reason: logTail.isEmpty ? "Timed out waiting for the local proxy listener on 127.0.0.1:\(port)." : logTail
        )
    }

    private func waitForProxyReady(elevatedPID: Int32, logPath: String, timeout: TimeInterval = 8) throws {
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            if !isPIDRunning(elevatedPID) {
                let logTail = readLogTail(path: logPath)
                throw SingboxRuntimeError.proxyStartupFailed(
                    reason: logTail.isEmpty ? "elevated sing-box exited before opening the local proxy port." : logTail
                )
            }

            if isLocalProxyReachable(port: SingboxConfigBuilder.localProxyPort) {
                appendOutput(readLogTail(path: logPath))
                return
            }

            Thread.sleep(forTimeInterval: 0.2)
        }

        let logTail = readLogTail(path: logPath)
        throw SingboxRuntimeError.proxyStartupFailed(
            reason: logTail.isEmpty ? "Timed out waiting for elevated sing-box on 127.0.0.1:\(SingboxConfigBuilder.localProxyPort)." : logTail
        )
    }

    private func waitForElevatedRuntimeAlive(elevatedPID: Int32, logPath: String, timeout: TimeInterval = 3) throws {
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            if !isPIDRunning(elevatedPID) {
                let logTail = readLogTail(path: logPath)
                throw SingboxRuntimeError.proxyStartupFailed(
                    reason: logTail.isEmpty ? "elevated sing-box exited before TUN mode became ready." : logTail
                )
            }

            Thread.sleep(forTimeInterval: 0.2)
        }

        appendOutput(readLogTail(path: logPath))
    }

    private func waitForProxiedHTTPReady(
        process: Process,
        elevatedPID: Int32,
        proxyPort: Int,
        url: String,
        timeout: TimeInterval = 15
    ) throws {
        let deadline = Date().addingTimeInterval(timeout)
        var lastProbeError = ""

        while Date() < deadline {
            guard process.isRunning else {
                throw SingboxRuntimeError.proxyStartupFailed(reason: "xray exited during the connectivity check.")
            }
            guard isPIDRunning(elevatedPID) else {
                throw SingboxRuntimeError.proxyStartupFailed(reason: "TUN exited during the connectivity check.")
            }

            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            probe.arguments = [
                "--silent",
                "--show-error",
                "--fail",
                "--max-time",
                "4",
                "--socks5-hostname",
                "\(SingboxConfigBuilder.loopbackProxyHost):\(proxyPort)",
                "--output",
                "/dev/null",
                url
            ]

            let stderr = Pipe()
            probe.standardError = stderr

            do {
                try probe.run()
                probe.waitUntilExit()
                if probe.terminationStatus == 0 {
                    return
                }
                lastProbeError = String(
                    decoding: stderr.fileHandleForReading.readDataToEndOfFile(),
                    as: UTF8.self
                ).trimmingCharacters(in: .whitespacesAndNewlines)
            } catch {
                lastProbeError = error.localizedDescription
            }

            Thread.sleep(forTimeInterval: 0.4)
        }

        let reason = lastProbeError.isEmpty
            ? "The selected config did not respond to the connectivity check."
            : "The selected config did not respond to the connectivity check: \(lastProbeError)"
        throw SingboxRuntimeError.proxyStartupFailed(reason: reason)
    }

    private func isPIDRunning(_ pid: Int32) -> Bool {
        if kill(pid, 0) == 0 {
            return true
        }

        // Elevated TUN processes run as root. For an unprivileged app, EPERM
        // means the process exists but cannot be signalled, not that it died.
        return errno == EPERM
    }

    private func readLogTail(path: String, lineLimit: Int = 40) -> String {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let text = String(data: data, encoding: .utf8) else {
            return ""
        }

        return text
            .split(separator: "\n")
            .suffix(lineLimit)
            .joined(separator: "\n")
    }

    private func isLocalProxyReachable(port: Int = SingboxConfigBuilder.localProxyPort) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        process.arguments = [
            "-z",
            "-G",
            "1",
            SingboxConfigBuilder.loopbackProxyHost,
            String(port)
        ]

        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}

public enum SingboxRuntimeError: LocalizedError {
    case binaryNotFound(environmentKey: String)
    case proxyStartupFailed(reason: String)
    case cleanupFailed(reason: String)
    case elevatedCommandFailed(reason: String)

    public var errorDescription: String? {
        switch self {
        case let .binaryNotFound(environmentKey):
            return """
            sing-box binary was not found. Bundle it into the app resources, install it at /opt/homebrew/bin/sing-box or /usr/local/bin/sing-box, or set \(environmentKey) to the executable path.
            """
        case let .proxyStartupFailed(reason):
            return "Local proxy did not become ready. \(reason)"
        case let .cleanupFailed(reason):
            return "Proxy cleanup did not complete successfully. \(reason)"
        case let .elevatedCommandFailed(reason):
            return "Administrator permission for TUN mode failed. \(reason)"
        }
    }
}
