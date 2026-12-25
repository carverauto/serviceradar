import AVFoundation
@preconcurrency import Flutter
import UIKit

#if canImport(RoomPlan)
    import RoomPlan
#endif

private final class SendableFlutterResult: @unchecked Sendable {
    let invoke: FlutterResult
    init(_ invoke: @escaping FlutterResult) {
        self.invoke = invoke
    }
}

/// Swift 6 Flutter plugin bridging `com.serviceradar.mobile/fieldsurvey` to the
/// native iOS LiDAR capability check and FieldSurvey capture module.
public final class FieldSurveyPlugin: NSObject, FlutterPlugin, @unchecked Sendable {
    public static let channelName = "com.serviceradar.mobile/fieldsurvey"
    static let lidarRequiredMessage =
        "FieldSurvey requires an iPhone or iPad with LiDAR"
    static let notImplementedMessage =
        "LiDAR room capture is not available in this build yet."

    public nonisolated static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: channelName,
            binaryMessenger: registrar.messenger()
        )
        let instance = FieldSurveyPlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    public nonisolated func handle(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        switch call.method {
        case "checkCapability":
            let status = Self.evaluateCapability()
            result(status)

        case "listLocalSurveys":
            result([[String: Any]]())

        case "startSurvey":
            guard Self.hasNonEmptyStrings(call.arguments, keys: ["serverUrl", "bearerToken"]) else {
                result(
                    FlutterError(
                        code: "invalid_args",
                        message: "serverUrl and bearerToken are required",
                        details: nil
                    )
                )
                return
            }
            let capability = Self.evaluateCapability()
            guard (capability["supported"] as? Bool) == true else {
                result([
                    "ok": false,
                    "message": (capability["reason"] as? String) ?? Self.lidarRequiredMessage,
                ])
                return
            }
            let sendableResult = SendableFlutterResult(result)
            requestCameraPermissionLazily { granted in
                guard granted else {
                    sendableResult.invoke([
                        "ok": false,
                        "message": "Camera permission is required to start a LiDAR survey.",
                    ])
                    return
                }
                sendableResult.invoke(Self.notImplementedError())
            }

        case "uploadSurvey":
            guard
                Self.hasNonEmptyStrings(
                    call.arguments,
                    keys: ["surveyId", "serverUrl", "bearerToken"]
                )
            else {
                result(
                    FlutterError(
                        code: "invalid_args",
                        message: "surveyId, serverUrl, and bearerToken are required",
                        details: nil
                    )
                )
                return
            }
            result(Self.notImplementedError())

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private nonisolated static func hasNonEmptyStrings(
        _ arguments: Any?,
        keys: [String]
    ) -> Bool {
        guard let args = arguments as? [String: Any] else { return false }
        return keys.allSatisfy { key in
            guard let value = args[key] as? String else { return false }
            return !value.isEmpty
        }
    }

    nonisolated static func notImplementedError() -> FlutterError {
        FlutterError(
            code: "not_implemented",
            message: notImplementedMessage,
            details: nil
        )
    }

    nonisolated static func evaluateCapability() -> [String: Any] {
        #if canImport(RoomPlan) && !targetEnvironment(simulator)
            if RoomCaptureSession.isSupported {
                return [
                    "supported": true,
                    "hasLidar": true,
                ]
            }
            return [
                "supported": false,
                "hasLidar": false,
                "reason": lidarRequiredMessage,
            ]
        #else
            return [
                "supported": false,
                "hasLidar": false,
                "reason": lidarRequiredMessage,
            ]
        #endif
    }

    /// Requests camera permission only when the user explicitly starts a survey.
    private nonisolated func requestCameraPermissionLazily(
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            Task { @MainActor in
                completion(true)
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    completion(granted)
                }
            }
        case .denied, .restricted:
            Task { @MainActor in
                completion(false)
            }
        @unknown default:
            Task { @MainActor in
                completion(false)
            }
        }
    }
}
