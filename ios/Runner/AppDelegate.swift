import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
    private var linkChannel: FlutterMethodChannel?
    private var pendingLinks: [String] = []
    private var linkListenerAttached = false

    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        GeneratedPluginRegistrant.register(with: self)

        if let registrar = self.registrar(forPlugin: "IosVpnPlugin") {
            IosVpnPlugin.register(with: registrar)
        }

        if let registrar = self.registrar(forPlugin: "IosLinkPlugin") {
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

        if let url = launchOptions?[.url] as? URL {
            enqueueLink(url.absoluteString)
        }

        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    override func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        enqueueLink(url.absoluteString)
        return super.application(app, open: url, options: options) || true
    }

    private func enqueueLink(_ link: String) {
        if linkListenerAttached, let channel = linkChannel {
            DispatchQueue.main.async {
                channel.invokeMethod("link", arguments: link)
            }
        } else {
            pendingLinks.append(link)
        }
    }
}
