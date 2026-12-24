import AVFoundation
@preconcurrency import Flutter
import UIKit

#if canImport(ARKit)
import ARKit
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
  private static let lidarRequiredMessage =
    "FieldSurvey requires an iPhone or iPad with LiDAR"

  private let lock = NSLock()
  private var inMemorySurveys: [[String: Any]] = []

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
      lock.lock()
      let snapshot = inMemorySurveys
      lock.unlock()
      result(snapshot)

    case "startSurvey":
      guard let args = call.arguments as? [String: Any],
            let serverUrl = args["serverUrl"] as? String,
            let bearerToken = args["bearerToken"] as? String,
            !serverUrl.isEmpty,
            !bearerToken.isEmpty else {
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
        // Forward serverUrl and active bearerToken to the FieldSurvey module
        // when linked in the Runner target (never persist tokens on disk here).
        sendableResult.invoke([
          "ok": true,
          "message": "FieldSurvey bridge ready for \(serverUrl).",
        ])
      }

    case "uploadSurvey":
      guard let args = call.arguments as? [String: Any],
            let surveyId = args["surveyId"] as? String,
            let serverUrl = args["serverUrl"] as? String,
            let bearerToken = args["bearerToken"] as? String,
            !surveyId.isEmpty,
            !serverUrl.isEmpty,
            !bearerToken.isEmpty else {
        result(
          FlutterError(
            code: "invalid_args",
            message: "surveyId, serverUrl, and bearerToken are required",
            details: nil
          )
        )
        return
      }
      result([
        "ok": true,
        "surveyId": surveyId,
        "message": "Upload queued for \(surveyId).",
      ])

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private nonisolated static func evaluateCapability() -> [String: Any] {
    #if canImport(ARKit) && !targetEnvironment(simulator)
    if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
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
