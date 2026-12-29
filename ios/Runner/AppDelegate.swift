import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
    private var linkChannel: FlutterMethodChannel?
    private var pendingLinks: [String] = []
    private var linkListenerAttached = false
    private var customPluginsRegistered = false

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        if let url = launchOptions?[.url] as? URL {
            enqueueIncomingUrl(url)
        }
        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
        GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
        registerCustomPlugins(with: engineBridge.pluginRegistry)
    }

    private func registerCustomPlugins(with registry: FlutterPluginRegistry) {
        guard !customPluginsRegistered else { return }
        customPluginsRegistered = true

        if let registrar = registry.registrar(forPlugin: "IosVpnPlugin") {
            IosVpnPlugin.register(with: registrar)
        }

        if let registrar = registry.registrar(forPlugin: "IosLinkPlugin") {
            let channel = FlutterMethodChannel(
                name: "com.follow.clash/link",
                binaryMessenger: registrar.messenger()
            )
            channel.setMethodCallHandler { [weak self] call, result in
                guard let self = self else {
                    result(FlutterMethodNotImplemented)
                    return
                }
                if call.method == "takeLinks" {
                    self.linkListenerAttached = true
                    let links = self.pendingLinks
                    self.pendingLinks.removeAll()
                    result(links)
                } else {
                    result(FlutterMethodNotImplemented)
                }
            }
            self.linkChannel = channel
        }
    }

    override func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        enqueueIncomingUrl(url)
        return super.application(app, open: url, options: options) || true
    }

    func enqueueIncomingUrl(_ url: URL) {
        if url.isFileURL {
            if let staged = stageIncomingFile(url) {
                enqueueLink(staged.absoluteString)
            }
            return
        }
        enqueueLink(url.absoluteString)
    }

    private func stageIncomingFile(_ url: URL) -> URL? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let fm = FileManager.default
        let inboxDir = fm.temporaryDirectory.appendingPathComponent("flclash_inbox", isDirectory: true)
        try? fm.createDirectory(at: inboxDir, withIntermediateDirectories: true)
        let rawName = url.lastPathComponent.isEmpty ? "profile.yaml" : url.lastPathComponent
        let destUrl = inboxDir.appendingPathComponent("\(UUID().uuidString)_\(rawName)")
        do {
            if fm.fileExists(atPath: destUrl.path) {
                try fm.removeItem(at: destUrl)
            }
            try fm.copyItem(at: url, to: destUrl)
            return destUrl
        } catch {
            return nil
        }
    }

    func enqueueLink(_ link: String) {
        if linkListenerAttached, let channel = linkChannel {
            DispatchQueue.main.async {
                channel.invokeMethod("link", arguments: link)
            }
        } else {
            pendingLinks.append(link)
        }
    }
}
