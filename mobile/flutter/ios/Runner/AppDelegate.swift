@preconcurrency import Flutter
import Network
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
    override func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }

    nonisolated func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
        GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
        if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "FieldSurveyPlugin") {
            FieldSurveyPlugin.register(with: registrar)
        }
        if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "NetworkMeteringPlugin") {
            NetworkMeteringPlugin.register(with: registrar)
        }
    }
}

/// Bridges `com.serviceradar.mobile/network` so Dart can ask whether the
/// active path is expensive (cellular, hotspot) or constrained (Low Data Mode).
final class NetworkMeteringPlugin: NSObject, FlutterPlugin, @unchecked Sendable {
    static let channelName = "com.serviceradar.mobile/network"

    private let monitor = NWPathMonitor()

    override init() {
        super.init()
        monitor.start(queue: DispatchQueue(label: "com.serviceradar.mobile.network-metering"))
    }

    deinit {
        monitor.cancel()
    }

    nonisolated static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger()
        )
        registrar.addMethodCallDelegate(NetworkMeteringPlugin(), channel: channel)
    }

    nonisolated func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "isMetered":
            let path = monitor.currentPath
            result(path.isExpensive || path.isConstrained)
        default:
            result(FlutterMethodNotImplemented)
        }
    }
}
