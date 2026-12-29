import Foundation
import Network
import NetworkExtension
import Security
import os.log

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let logger = OSLog(subsystem: "com.follow.clash.PacketTunnel", category: "Tunnel")
    private let workQueue = DispatchQueue(label: "com.follow.clash.PacketTunnel.work", qos: .userInitiated)
    private let metaLock = NSLock()

    private var client: ConcordClient?
    private var memorySource: DispatchSourceMemoryPressure?
    private var pathMonitor: Network.NWPathMonitor?
    private var pathDebounceWork: DispatchWorkItem?
    private var lastPathInterfaceSignature: String?
    private var tunnelDnsHosts: Set<String> = []
    private var sessionFilePath: String?
    private var _activeSessionMetadata: Data?

    private var activeSessionMetadata: Data? {
        get {
            metaLock.lock()
            defer { metaLock.unlock() }
            return _activeSessionMetadata
        }
        set {
            metaLock.lock()
            _activeSessionMetadata = newValue
            metaLock.unlock()
        }
    }

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        workQueue.async { [weak self] in
            guard let self = self else {
                completionHandler(NSError(domain: "FlClash", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "Tunnel provider deallocated",
                ]))
                return
            }
            self.performStart(options: options, completionHandler: completionHandler)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        workQueue.async { [weak self] in
            self?.performStop()
            completionHandler()
            // Concord's process-wide listener is single-shot (`concord_listen` returns -7 after
            // `concord_listen_stop`), so exiting cleanly after teardown ensures the next VPN start
            // gets a fresh extension process.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.05) {
                exit(0)
            }
        }
    }

    override func handleAppMessage(
        _ messageData: Data,
        completionHandler: ((Data?) -> Void)?
    ) {
        let command = String(data: messageData, encoding: .utf8) ?? ""
        if command == "status" || command == "ping" {
            completionHandler?(self.activeSessionMetadata)
        } else {
            completionHandler?(nil)
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    override func wake() {
        workQueue.async { [weak self] in
            guard let self = self, let rpc = self.client else { return }
            let dnsServers = self.readUnderlyingDnsServers()
            var params: [String: Any] = ["interfaceChanged": false]
            if !dnsServers.isEmpty {
                params["dnsServers"] = dnsServers
            }
            _ = try? rpc.call(method: "network.update", params: params, timeout: 3.0)
        }
    }

    // MARK: - Startup Sequence

    private func performStart(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        do {
            let paths = try resolvePaths(options: options)
            let bootConfig = TunnelBootConfig.load(
                from: paths.bootPath,
                fallbackHome: paths.homePath
            )
            let token = resolveToken(options: options)
            let builtSettings = TunSettingsBuilder.build(from: bootConfig)
            self.tunnelDnsHosts = builtSettings.tunnelDnsHosts
            self.sessionFilePath = paths.sessionPath
            try? FileManager.default.removeItem(atPath: paths.sessionPath)

            // Capture underlying carrier/Wi-Fi DNS BEFORE setTunnelNetworkSettings replaces system DNS.
            let preTunnelDns = readUnderlyingDnsServers()
            let initialDns = !preTunnelDns.isEmpty ? preTunnelDns : bootConfig.systemDns

            os_log("Starting Concord core in %{public}@", log: logger, type: .info, bootConfig.homePath)
            guard concord_start(nil) == 0 else {
                throw makeError(1, "concord_start failed")
            }

            installMemoryPressureHandler()

            let rpc = ConcordClient()
            try rpc.open()
            self.client = rpc

            _ = try rpc.call(
                method: "core.hello",
                params: [
                    "protocol": ["min": 1, "max": 1],
                    "client": ["name": "flclash-ios-tunnel", "version": "1"],
                ],
                timeout: 10.0
            )

            _ = try rpc.call(
                method: "core.init",
                params: ["home": bootConfig.homePath],
                timeout: 15.0
            )

            if !initialDns.isEmpty {
                _ = try? rpc.call(
                    method: "network.update",
                    params: [
                        "interfaceChanged": false,
                        "dnsServers": initialDns,
                    ],
                    timeout: 5.0
                )
            }

            try applyInitialConfig(rpc: rpc, config: bootConfig)

            try applyNetworkSettingsSync(builtSettings.networkSettings)

            let rawUtunFd = try findUtunFileDescriptor()
            let dupFd = dup(rawUtunFd)
            guard dupFd >= 0 else {
                throw makeError(2, "dup(utunFd) failed with errno \(errno)")
            }
            let adoptedHandle = concord_adopt_fd(dupFd)
            guard adoptedHandle != 0 else {
                throw makeError(3, "concord_adopt_fd returned 0")
            }

            var tunParams: [String: Any] = [
                "source": [
                    "kind": "inherited",
                    "handle": adoptedHandle,
                ],
                "mtu": builtSettings.mtu,
                "address": builtSettings.addresses,
                "dns": builtSettings.tunDns,
            ]
            if !bootConfig.congestionController.isEmpty {
                tunParams["congestionController"] = bootConfig.congestionController
            }
            _ = try rpc.call(method: "tun.start", params: tunParams, timeout: 15.0)
            _ = try rpc.call(method: "engine.start", params: [:], timeout: 15.0)

            let listenCode = paths.socketPath.withCString { pathPtr in
                token.withCString { tokenPtr in
                    concord_listen(pathPtr, tokenPtr)
                }
            }
            guard listenCode == 0 else {
                throw makeError(Int(listenCode), "concord_listen failed with code \(listenCode) at \(paths.socketPath)")
            }

            let sessionMeta: [String: Any] = [
                "socketPath": paths.socketPath,
                "token": token,
                "startedAt": Int64(Date().timeIntervalSince1970 * 1000.0),
                "pid": Int(ProcessInfo.processInfo.processIdentifier),
            ]
            if let metaData = try? JSONSerialization.data(withJSONObject: sessionMeta, options: []) {
                self.activeSessionMetadata = metaData
                try? metaData.write(to: URL(fileURLWithPath: paths.sessionPath), options: .atomic)
            }

            startNetworkMonitor(rpc: rpc)
            os_log("FlClash PacketTunnel started cleanly (MTU=%d)", log: logger, type: .info, builtSettings.mtu)
            completionHandler(nil)
        } catch {
            os_log("FlClash PacketTunnel startup failed: %{public}@", log: logger, type: .error, error.localizedDescription)
            performStop()
            completionHandler(error)
        }
    }

    private func applyInitialConfig(rpc: ConcordClient, config: TunnelBootConfig) throws {
        var replay: [String: Any] = [:]
        if !config.platformSecrets.isEmpty {
            replay["platform"] = config.platformSecrets
        }
        do {
            _ = try rpc.call(
                method: "config.apply",
                params: [
                    "source": [
                        "replay": replay,
                    ],
                ],
                timeout: 30.0
            )
        } catch let ConcordClientError.rpcError(code, _, _) where code == "conflict" {
            // Cold start before any profile has been applied: load built-in fallback config so
            // the tunnel still comes up and Flutter can apply a profile once connected.
            _ = try rpc.call(
                method: "config.apply",
                params: [
                    "source": [
                        "fallback": [
                            "reason": "no saved profile",
                            "selection": [:] as [String: String],
                            "options": [:] as [String: Any],
                            "host": config.platformSecrets,
                            "tailscaleInbound": [:] as [String: Any],
                        ],
                    ],
                ],
                timeout: 15.0
            )
        }
    }

    private func applyNetworkSettingsSync(_ settings: NEPacketTunnelNetworkSettings) throws {
        let semaphore = DispatchSemaphore(value: 0)
        var capturedError: Error?
        setTunnelNetworkSettings(settings) { error in
            capturedError = error
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + 15.0) == .timedOut {
            throw makeError(4, "setTunnelNetworkSettings timed out")
        }
        if let err = capturedError {
            throw err
        }
    }

    private func findUtunFileDescriptor() throws -> Int32 {
        if let fd = packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32, fd >= 0 {
            return fd
        }
        let scanned = concord_find_utun_fd()
        if scanned >= 0 {
            return scanned
        }
        throw makeError(5, "Unable to locate kernel utun file descriptor")
    }

    private func performStop() {
        pathDebounceWork?.cancel()
        pathDebounceWork = nil
        pathMonitor?.cancel()
        pathMonitor = nil

        memorySource?.cancel()
        memorySource = nil

        concord_listen_stop()
        activeSessionMetadata = nil

        if let sessionPath = sessionFilePath {
            try? FileManager.default.removeItem(atPath: sessionPath)
        }

        if let rpc = client {
            _ = try? rpc.call(method: "tun.stop", params: [:], timeout: 2.0)
            _ = try? rpc.call(method: "engine.stop", params: [:], timeout: 2.0)
            rpc.close()
            client = nil
        }
    }

    // MARK: - Memory Pressure & Network Path

    private func installMemoryPressureHandler() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak source] in
            guard let source = source else { return }
            let event = source.data
            if event.contains(.critical) {
                concord_memory_pressure(3)
            } else if event.contains(.warning) {
                concord_memory_pressure(2)
            } else if event.contains(.normal) {
                concord_memory_pressure(0)
            }
        }
        source.resume()
        self.memorySource = source
    }

    private func startNetworkMonitor(rpc: ConcordClient) {
        let monitor = Network.NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self, weak rpc] (path: Network.NWPath) in
            guard let self = self else { return }
            self.pathDebounceWork?.cancel()
            let work = DispatchWorkItem { [weak self, weak rpc] in
                guard let self = self, let rpc = rpc else { return }
                let interfaces = path.availableInterfaces
                    .filter { $0.type != .other }
                    .map { "\($0.name):\($0.type)" }
                    .sorted()
                    .joined(separator: ",")
                let previous = self.lastPathInterfaceSignature
                if !interfaces.isEmpty {
                    self.lastPathInterfaceSignature = interfaces
                }
                let interfaceChanged = previous != nil
                    && !interfaces.isEmpty
                    && previous != interfaces

                let dnsServers = self.readUnderlyingDnsServers()
                var params: [String: Any] = [
                    "interfaceChanged": interfaceChanged,
                ]
                if !dnsServers.isEmpty {
                    params["dnsServers"] = dnsServers
                }
                _ = try? rpc.call(method: "network.update", params: params, timeout: 3.0)
            }
            self.pathDebounceWork = work
            self.workQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
        monitor.start(queue: workQueue)
        self.pathMonitor = monitor
    }

    private func readUnderlyingDnsServers() -> [String] {
        var buf = [CChar](repeating: 0, count: 1024)
        let written = concord_get_system_dns(&buf, buf.count)
        guard written > 0 else { return [] }
        let raw = String(cString: buf)
        return raw
            .split(separator: ",")
            .map(String.init)
            .filter { entry in
                let host: String
                if entry.hasPrefix("["), let end = entry.firstIndex(of: "]") {
                    host = String(entry[entry.index(after: entry.startIndex)..<end])
                } else if let colon = entry.lastIndex(of: ":") {
                    host = String(entry[..<colon])
                } else {
                    host = entry
                }
                return !host.isEmpty
                    && host != "127.0.0.1"
                    && host != "::1"
                    && !tunnelDnsHosts.contains(host)
            }
    }

    // MARK: - Path & Token Resolution

    private struct ResolvedPaths {
        let containerPath: String
        let homePath: String
        let socketPath: String
        let sessionPath: String
        let bootPath: String
    }

    private func resolvePaths(options: [String: NSObject]?) throws -> ResolvedPaths {
        guard let containerUrl = resolveAppGroupContainer() else {
            throw makeError(6, "App Group container unavailable in PacketTunnel")
        }
        let defaultHome = containerUrl.appendingPathComponent("FlClash", isDirectory: true)
        try? FileManager.default.createDirectory(at: defaultHome, withIntermediateDirectories: true)

        let protoConfig = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        let homePath = (options?["homePath"] as? String)
            ?? (protoConfig?["homePath"] as? String)
            ?? defaultHome.path
        let socketPath = (options?["socketPath"] as? String)
            ?? (protoConfig?["socketPath"] as? String)
            ?? containerUrl.appendingPathComponent("c.sock").path
        let bootPath = (options?["bootPath"] as? String)
            ?? (protoConfig?["bootPath"] as? String)
            ?? defaultHome.appendingPathComponent("tunnel_boot.json").path
        let sessionPath = containerUrl.appendingPathComponent("s.json").path

        return ResolvedPaths(
            containerPath: containerUrl.path,
            homePath: homePath,
            socketPath: socketPath,
            sessionPath: sessionPath,
            bootPath: bootPath
        )
    }

    private func readProvisioningAppGroups() -> [String] {
        let candidateUrls: [URL] = [
            Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
            Bundle.main.bundleURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("embedded.mobileprovision"),
        ].compactMap { $0 }

        for url in candidateUrls {
            guard let data = try? Data(contentsOf: url),
                  let startRange = data.range(of: Data("<?xml".utf8)),
                  let endRange = data.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<data.endIndex) else {
                continue
            }
            let plistData = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
            if let plist = try? PropertyListSerialization.propertyList(
                from: plistData,
                options: [],
                format: nil
            ) as? [String: Any],
               let entitlements = plist["Entitlements"] as? [String: Any],
               let groups = entitlements["com.apple.security.application-groups"] as? [String] {
                let valid = groups.filter { !$0.isEmpty }.sorted()
                if !valid.isEmpty {
                    return valid
                }
            }
        }
        return []
    }

    private func resolveAppGroupContainer() -> URL? {
        var candidates: [String] = []
        for group in readProvisioningAppGroups() {
            if !candidates.contains(group) {
                candidates.append(group)
            }
        }
        if let configured = Bundle.main.object(forInfoDictionaryKey: "FLCLASH_APP_GROUP") as? String,
           !configured.isEmpty,
           !configured.hasPrefix("$("),
           !candidates.contains(configured) {
            candidates.append(configured)
        }
        let extBundleId = Bundle.main.bundleIdentifier ?? "com.follow.clash.PacketTunnel"
        if let dot = extBundleId.lastIndex(of: ".") {
            let parentId = String(extBundleId[..<dot])
            let derived = "group.\(parentId)"
            if !candidates.contains(derived) {
                candidates.append(derived)
            }
        }
        let defaultGroup = "group.com.follow.clash"
        if !candidates.contains(defaultGroup) {
            candidates.append(defaultGroup)
        }
        for groupId in candidates {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId) {
                return url
            }
        }
        return nil
    }

    private func resolveToken(options: [String: NSObject]?) -> String {
        if let provided = options?["token"] as? String,
           provided.count == 32,
           provided.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) {
            return provided
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func makeError(_ code: Int, _ message: String) -> NSError {
        NSError(
            domain: "com.follow.clash.PacketTunnel",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
