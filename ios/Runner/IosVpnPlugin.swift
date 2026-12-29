import Flutter
import Foundation
import Network
import NetworkExtension
import UIKit

private func readRunnerSystemDnsServers() -> [String] {
    var buf = [CChar](repeating: 0, count: 1024)
    let written = concord_runner_get_system_dns(&buf, buf.count)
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
                && !host.hasPrefix("198.18.")
                && !host.lowercased().hasPrefix("fdfe:dcba:9876:")
        }
}

private final class IosNetworkStreamHandler: NSObject, FlutterStreamHandler {
    private let queue = DispatchQueue(label: "com.follow.clash.ios.network", qos: .utility)
    private var monitor: Network.NWPathMonitor?
    private var eventSink: FlutterEventSink?
    private var debounceWork: DispatchWorkItem?

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        self.eventSink = events
        let monitor = Network.NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.scheduleEmit(for: path)
        }
        monitor.start(queue: queue)
        self.monitor = monitor
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        debounceWork?.cancel()
        debounceWork = nil
        monitor?.cancel()
        monitor = nil
        eventSink = nil
        return nil
    }

    deinit {
        debounceWork?.cancel()
        monitor?.cancel()
    }

    private func scheduleEmit(for path: Network.NWPath) {
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.emit(path: path)
        }
        debounceWork = work
        queue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func emit(path: Network.NWPath) {
        let wifi = path.usesInterfaceType(.wifi)
        let vpn = path.availableInterfaces.contains { iface in
            iface.type == .other && iface.name.hasPrefix("utun")
        }
        let uplink = path.availableInterfaces
            .filter { $0.type != .other }
            .map { "\($0.name):\($0.type)" }
            .sorted()
            .joined(separator: ",")
        let dnsServers = readRunnerSystemDnsServers()
        let payload: [String: Any] = [
            "wifi": wifi,
            "vpn": vpn,
            "uplink": uplink,
            "dnsServers": dnsServers,
        ]
        DispatchQueue.main.async { [weak self] in
            self?.eventSink?(payload)
        }
    }
}

final class IosVpnPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
    private static let methodChannelName = "com.follow.clash/ios_vpn"
    private static let eventChannelName = "com.follow.clash/ios_vpn/status"
    private static let networkEventChannelName = "com.follow.clash/ios_vpn/network"

    private let networkHandler = IosNetworkStreamHandler()
    private var eventSink: FlutterEventSink?
    private var statusObserver: NSObjectProtocol?
    private var memoryObserver: NSObjectProtocol?
    private var cachedManager: NETunnelProviderManager?

    private var runnerBundleId: String {
        Bundle.main.bundleIdentifier ?? "com.follow.clash"
    }

    private var providerBundleId: String {
        if let pluginsUrl = Bundle.main.builtInPlugInsURL,
           let items = try? FileManager.default.contentsOfDirectory(
               at: pluginsUrl,
               includingPropertiesForKeys: nil
           ) {
            for item in items where item.pathExtension == "appex" {
                let plistUrl = item.appendingPathComponent("Info.plist")
                if let plist = NSDictionary(contentsOf: plistUrl) as? [String: Any],
                   let ext = plist["NSExtension"] as? [String: Any],
                   (ext["NSExtensionPointIdentifier"] as? String) == "com.apple.networkextension.packet-tunnel",
                   let extId = plist["CFBundleIdentifier"] as? String,
                   !extId.isEmpty {
                    return extId
                }
            }
        }
        return "\(runnerBundleId).PacketTunnel"
    }

    static func register(with registrar: FlutterPluginRegistrar) {
        let instance = IosVpnPlugin()
        let methodChannel = FlutterMethodChannel(
            name: methodChannelName,
            binaryMessenger: registrar.messenger()
        )
        registrar.addMethodCallDelegate(instance, channel: methodChannel)

        let eventChannel = FlutterEventChannel(
            name: eventChannelName,
            binaryMessenger: registrar.messenger()
        )
        eventChannel.setStreamHandler(instance)

        let networkChannel = FlutterEventChannel(
            name: networkEventChannelName,
            binaryMessenger: registrar.messenger()
        )
        networkChannel.setStreamHandler(instance.networkHandler)
        instance.startObserving()
    }

    private func startObserving() {
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self = self else { return }
            guard let connection = notification.object as? NETunnelProviderSession else {
                return
            }
            if let manager = self.cachedManager, connection !== manager.connection {
                return
            }
            self.emitStatus(for: connection)
        }

        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            concord_memory_pressure(2)
        }
    }

    deinit {
        if let observer = statusObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = memoryObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - App Group Resolution

    private func readProvisioningAppGroups() -> [String] {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let startRange = data.range(of: Data("<?xml".utf8)),
              let endRange = data.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<data.endIndex) else {
            return []
        }
        let plistData = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard let plist = try? PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: nil
        ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        return groups.filter { !$0.isEmpty }.sorted()
    }

    private func resolveAppGroupContainer() -> (groupId: String, url: URL)? {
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
        let derived = "group.\(runnerBundleId)"
        if !candidates.contains(derived) {
            candidates.append(derived)
        }
        let fallbackDefault = "group.com.follow.clash"
        if !candidates.contains(fallbackDefault) {
            candidates.append(fallbackDefault)
        }
        for groupId in candidates {
            if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId) {
                return (groupId, url)
            }
        }
        return nil
    }

    private func sharedPaths() -> [String: Any] {
        let fm = FileManager.default
        if let resolved = resolveAppGroupContainer() {
            let homeUrl = resolved.url.appendingPathComponent("FlClash", isDirectory: true)
            try? fm.createDirectory(at: homeUrl, withIntermediateDirectories: true)
            let socketUrl = resolved.url.appendingPathComponent("c.sock", isDirectory: false)
            let sessionUrl = resolved.url.appendingPathComponent("s.json", isDirectory: false)
            let bootUrl = homeUrl.appendingPathComponent("tunnel_boot.json", isDirectory: false)
            return [
                "available": true,
                "appGroup": resolved.groupId,
                "bundleId": runnerBundleId,
                "providerBundleId": providerBundleId,
                "containerPath": resolved.url.path,
                "homePath": homeUrl.path,
                "socketPath": socketUrl.path,
                "sessionPath": sessionUrl.path,
                "bootPath": bootUrl.path,
            ]
        }

        let supportUrl = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let homeUrl = supportUrl.appendingPathComponent("FlClash", isDirectory: true)
        try? fm.createDirectory(at: homeUrl, withIntermediateDirectories: true)
        return [
            "available": false,
            "appGroup": "",
            "bundleId": runnerBundleId,
            "providerBundleId": providerBundleId,
            "containerPath": supportUrl.path,
            "homePath": homeUrl.path,
            "socketPath": supportUrl.appendingPathComponent("c.sock").path,
            "sessionPath": supportUrl.appendingPathComponent("s.json").path,
            "bootPath": homeUrl.appendingPathComponent("tunnel_boot.json").path,
        ]
    }

    // MARK: - MethodChannel

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "getPaths":
            result(sharedPaths())
        case "getOsMajorVersion":
            result(Int(ProcessInfo.processInfo.operatingSystemVersion.majorVersion))
        case "getSystemDns":
            result(readRunnerSystemDnsServers())
        case "getStatus":
            fetchStatus(result: result)
        case "startVpn":
            let args = call.arguments as? [String: Any] ?? [:]
            startVpn(args: args, result: result)
        case "stopVpn":
            stopVpn(result: result)
        case "setMemoryPressure":
            let level = (call.arguments as? [String: Any])?["level"] as? Int32 ?? 0
            concord_memory_pressure(level)
            result(true)
        case "openAppSettings":
            DispatchQueue.main.async {
                guard let url = URL(string: UIApplication.openSettingsURLString) else {
                    result(false)
                    return
                }
                UIApplication.shared.open(url, options: [:]) { ok in
                    result(ok)
                }
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - EventChannel

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        self.eventSink = events
        loadOrFindManager { [weak self] manager, _ in
            guard let self = self else { return }
            if let session = manager?.connection as? NETunnelProviderSession {
                self.emitStatus(for: session)
            } else {
                events(self.statusPayload(status: .disconnected, connectedDate: nil, sessionInfo: nil))
            }
        }
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        self.eventSink = nil
        return nil
    }

    // MARK: - NETunnelProviderManager Helpers

    private func loadOrFindManager(completion: @escaping (NETunnelProviderManager?, Error?) -> Void) {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
            guard let self = self else { return }
            if let error = error {
                completion(nil, error)
                return
            }
            let targetId = self.providerBundleId
            let matched = managers?.first(where: { manager in
                (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == targetId
            }) ?? managers?.first
            self.cachedManager = matched
            completion(matched, nil)
        }
    }

    private func fetchStatus(result: @escaping FlutterResult) {
        loadOrFindManager { [weak self] manager, error in
            guard let self = self else { return }
            if let error = error {
                result(FlutterError(code: "VPN_LOAD_FAILED", message: error.localizedDescription, details: nil))
                return
            }
            guard let session = manager?.connection as? NETunnelProviderSession else {
                result(self.statusPayload(status: .disconnected, connectedDate: nil, sessionInfo: nil))
                return
            }
            let status = session.status
            let connectedDate = session.connectedDate
            if status == .connected {
                self.queryTunnelSession(session: session) { info in
                    result(self.statusPayload(status: status, connectedDate: connectedDate, sessionInfo: info))
                }
            } else {
                result(self.statusPayload(status: status, connectedDate: connectedDate, sessionInfo: nil))
            }
        }
    }

    private func emitStatus(for session: NETunnelProviderSession) {
        guard let sink = self.eventSink else { return }
        let status = session.status
        let connectedDate = session.connectedDate
        if status == .connected {
            queryTunnelSession(session: session) { [weak self] info in
                guard let self = self, let sink = self.eventSink else { return }
                DispatchQueue.main.async {
                    sink(self.statusPayload(status: status, connectedDate: connectedDate, sessionInfo: info))
                }
            }
        } else {
            DispatchQueue.main.async {
                sink(self.statusPayload(status: status, connectedDate: connectedDate, sessionInfo: nil))
            }
        }
    }

    private func queryTunnelSession(
        session: NETunnelProviderSession,
        completion: @escaping ([String: Any]?) -> Void
    ) {
        guard let payload = "status".data(using: .utf8) else {
            DispatchQueue.main.async {
                completion(self.readSessionFile())
            }
            return
        }
        var settled = false
        let timer = DispatchSource.makeTimerSource(queue: .main)
        func finishOnMain(_ info: [String: Any]?) {
            DispatchQueue.main.async {
                guard !settled else { return }
                settled = true
                timer.cancel()
                completion(info)
            }
        }
        timer.schedule(deadline: .now() + 2.0)
        timer.setEventHandler { [weak self] in
            finishOnMain(self?.readSessionFile())
        }
        timer.resume()
        do {
            try session.sendProviderMessage(payload) { [weak self] response in
                if let data = response,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    finishOnMain(obj)
                    return
                }
                finishOnMain(self?.readSessionFile())
            }
        } catch {
            finishOnMain(readSessionFile())
        }
    }

    private func readSessionFile() -> [String: Any]? {
        let paths = sharedPaths()
        guard let sessionPath = paths["sessionPath"] as? String else { return nil }
        guard let data = FileManager.default.contents(atPath: sessionPath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private func startVpn(args: [String: Any], result: @escaping FlutterResult) {
        let paths = sharedPaths()
        guard (paths["available"] as? Bool) == true else {
            result(FlutterError(
                code: "APP_GROUP_UNAVAILABLE",
                message: "App Group container is unavailable. Check signing entitlements for \(runnerBundleId) and \(providerBundleId).",
                details: nil
            ))
            return
        }

        let token = (args["token"] as? String) ?? ""
        let excludeLocalNetworks = (args["excludeLocalNetworks"] as? Bool) ?? true
        let socketPath = (args["socketPath"] as? String) ?? (paths["socketPath"] as? String ?? "")
        let homePath = (args["homePath"] as? String) ?? (paths["homePath"] as? String ?? "")
        let bootPath = (args["bootPath"] as? String) ?? (paths["bootPath"] as? String ?? "")

        loadOrFindManager { [weak self] existing, error in
            guard let self = self else { return }
            if let error = error {
                result(FlutterError(code: "VPN_LOAD_FAILED", message: error.localizedDescription, details: nil))
                return
            }

            let manager = existing ?? NETunnelProviderManager()
            let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
                ?? NETunnelProviderProtocol()
            proto.providerBundleIdentifier = self.providerBundleId
            proto.serverAddress = "FlClash"
            proto.includeAllNetworks = false
            proto.excludeLocalNetworks = excludeLocalNetworks
            if #available(iOS 16.4, *) {
                proto.excludeCellularServices = false
                proto.excludeAPNs = true
            }
            proto.providerConfiguration = [
                "homePath": homePath,
                "socketPath": socketPath,
                "bootPath": bootPath,
            ]

            manager.protocolConfiguration = proto
            manager.localizedDescription = "FlClash"
            manager.isEnabled = true

            manager.saveToPreferences { saveError in
                if let saveError = saveError {
                    result(FlutterError(
                        code: "VPN_SAVE_FAILED",
                        message: saveError.localizedDescription,
                        details: nil
                    ))
                    return
                }

                manager.loadFromPreferences { reloadError in
                    if let reloadError = reloadError {
                        result(FlutterError(
                            code: "VPN_RELOAD_FAILED",
                            message: reloadError.localizedDescription,
                            details: nil
                        ))
                        return
                    }

                    self.cachedManager = manager
                    guard let session = manager.connection as? NETunnelProviderSession else {
                        result(FlutterError(
                            code: "VPN_SESSION_UNAVAILABLE",
                            message: "Tunnel provider session is unavailable",
                            details: nil
                        ))
                        return
                    }

                    if session.status == .connected {
                        self.queryTunnelSession(session: session) { info in
                            result(self.statusPayload(
                                status: .connected,
                                connectedDate: session.connectedDate,
                                sessionInfo: info
                            ))
                        }
                        return
                    }

                    if let sessionPath = paths["sessionPath"] as? String {
                        try? FileManager.default.removeItem(atPath: sessionPath)
                    }

                    let startOptions: [String: NSObject] = [
                        "token": token as NSString,
                        "socketPath": socketPath as NSString,
                        "homePath": homePath as NSString,
                        "bootPath": bootPath as NSString,
                    ]

                    self.waitForConnection(session: session, timeout: 25.0) { status, waitError in
                        if let waitError = waitError {
                            result(FlutterError(
                                code: "VPN_START_FAILED",
                                message: waitError,
                                details: nil
                            ))
                            return
                        }
                        self.queryTunnelSession(session: session) { info in
                            result(self.statusPayload(
                                status: status,
                                connectedDate: session.connectedDate,
                                sessionInfo: info
                            ))
                        }
                    }

                    do {
                        try session.startVPNTunnel(options: startOptions)
                    } catch {
                        NotificationCenter.default.post(
                            name: NSNotification.Name("FlClashStartVpnImmediateError"),
                            object: session,
                            userInfo: ["error": error.localizedDescription]
                        )
                    }
                }
            }
        }
    }

    private func waitForConnection(
        session: NETunnelProviderSession,
        timeout: TimeInterval,
        completion: @escaping (NEVPNStatus, String?) -> Void
    ) {
        var settled = false
        var sawConnecting = session.status == .connecting || session.status == .reasserting
        var observer: NSObjectProtocol?
        var errorObserver: NSObjectProtocol?
        let timer = DispatchSource.makeTimerSource(queue: .main)

        func finish(_ status: NEVPNStatus, _ error: String?) {
            guard !settled else { return }
            settled = true
            timer.cancel()
            if let obs = observer {
                NotificationCenter.default.removeObserver(obs)
                observer = nil
            }
            if let obs = errorObserver {
                NotificationCenter.default.removeObserver(obs)
                errorObserver = nil
            }
            completion(status, error)
        }

        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: session,
            queue: .main
        ) { _ in
            switch session.status {
            case .connecting, .reasserting:
                sawConnecting = true
            case .connected:
                finish(.connected, nil)
            case .disconnected:
                guard sawConnecting else { return }
                if #available(iOS 16.0, *) {
                    session.fetchLastDisconnectError { err in
                        DispatchQueue.main.async {
                            let msg: String
                            if let detail = err?.localizedDescription, !detail.isEmpty {
                                msg = "PacketTunnel disconnected: \(detail)"
                            } else {
                                msg = "PacketTunnel disconnected during startup"
                            }
                            finish(.disconnected, msg)
                        }
                    }
                } else {
                    finish(.disconnected, "PacketTunnel disconnected during startup")
                }
            case .invalid:
                finish(.invalid, "VPN configuration is invalid")
            default:
                break
            }
        }

        errorObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("FlClashStartVpnImmediateError"),
            object: session,
            queue: .main
        ) { note in
            let message = (note.userInfo?["error"] as? String) ?? "Failed to start VPN tunnel"
            finish(session.status, message)
        }

        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            finish(session.status, "Timed out waiting for PacketTunnel to connect")
        }
        timer.resume()
    }

    private func stopVpn(result: @escaping FlutterResult) {
        loadOrFindManager { manager, error in
            if let error = error {
                result(FlutterError(code: "VPN_LOAD_FAILED", message: error.localizedDescription, details: nil))
                return
            }
            guard let session = manager?.connection as? NETunnelProviderSession else {
                result(true)
                return
            }
            if session.status == .disconnected || session.status == .invalid {
                result(true)
                return
            }

            var settled = false
            var observer: NSObjectProtocol?
            let timer = DispatchSource.makeTimerSource(queue: .main)

            func finish() {
                guard !settled else { return }
                settled = true
                timer.cancel()
                if let obs = observer {
                    NotificationCenter.default.removeObserver(obs)
                    observer = nil
                }
                result(true)
            }

            observer = NotificationCenter.default.addObserver(
                forName: .NEVPNStatusDidChange,
                object: session,
                queue: .main
            ) { _ in
                if session.status == .disconnected || session.status == .invalid {
                    finish()
                }
            }

            timer.schedule(deadline: .now() + 8.0)
            timer.setEventHandler {
                finish()
            }
            timer.resume()

            session.stopVPNTunnel()
        }
    }

    private func statusPayload(
        status: NEVPNStatus,
        connectedDate: Date?,
        sessionInfo: [String: Any]?
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "status": statusName(status),
            "connected": status == .connected,
        ]
        if let date = connectedDate, status == .connected {
            payload["startedAt"] = Int64(date.timeIntervalSince1970 * 1000.0)
        } else if let started = sessionInfo?["startedAt"] as? Int64, status == .connected {
            payload["startedAt"] = started
        }
        if let info = sessionInfo {
            payload["session"] = info
        }
        return payload
    }

    private func statusName(_ status: NEVPNStatus) -> String {
        switch status {
        case .invalid: return "invalid"
        case .disconnected: return "disconnected"
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .reasserting: return "reasserting"
        case .disconnecting: return "disconnecting"
        @unknown default: return "unknown"
        }
    }
}
