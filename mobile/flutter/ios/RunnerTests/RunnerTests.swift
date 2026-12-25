import Flutter
import UIKit
import XCTest

@testable import Runner

final class FieldSurveyPluginTests: XCTestCase {
    private func invoke(_ method: String, _ arguments: Any? = nil) -> Any? {
        let plugin = FieldSurveyPlugin()
        var captured: Any?
        var called = false
        plugin.handle(FlutterMethodCall(methodName: method, arguments: arguments)) { value in
            captured = value
            called = true
        }
        XCTAssertTrue(called, "\(method) must answer synchronously in these cases")
        return captured
    }

    func testUnknownMethodReportsNotImplemented() {
        let value = invoke("doesNotExist") as AnyObject?
        XCTAssertTrue(value === FlutterMethodNotImplemented)
    }

    func testStartSurveyRejectsMissingBearerToken() {
        let error = invoke("startSurvey", ["serverUrl": "https://host01.example.com"]) as? FlutterError
        XCTAssertEqual(error?.code, "invalid_args")
    }

    func testStartSurveyRejectsEmptyServerUrl() {
        let error =
            invoke(
                "startSurvey",
                ["serverUrl": "", "bearerToken": "synthetic-token"]
            ) as? FlutterError
        XCTAssertEqual(error?.code, "invalid_args")
    }

    func testUploadSurveyRejectsMissingSurveyId() {
        let error =
            invoke(
                "uploadSurvey",
                ["serverUrl": "https://host01.example.com", "bearerToken": "synthetic-token"]
            ) as? FlutterError
        XCTAssertEqual(error?.code, "invalid_args")
    }

    func testUploadSurveyWithValidArgumentsReportsNotImplementedInsteadOfSucceeding() {
        let error =
            invoke(
                "uploadSurvey",
                [
                    "surveyId": "survey-01",
                    "serverUrl": "https://host01.example.com",
                    "bearerToken": "synthetic-token",
                ]
            ) as? FlutterError
        XCTAssertEqual(error?.code, "not_implemented")
    }

    func testListLocalSurveysIsEmptyWithoutCapture() {
        let surveys = invoke("listLocalSurveys") as? [[String: Any]]
        XCTAssertEqual(surveys?.count, 0)
    }

    #if targetEnvironment(simulator)
        func testSimulatorReportsLidarUnsupported() {
            let capability = invoke("checkCapability") as? [String: Any]
            XCTAssertEqual(capability?["supported"] as? Bool, false)
            XCTAssertEqual(capability?["hasLidar"] as? Bool, false)
            XCTAssertEqual(capability?["reason"] as? String, "FieldSurvey requires an iPhone or iPad with LiDAR")
        }

        func testStartSurveyOnSimulatorReportsLidarRequired() {
            let response =
                invoke(
                    "startSurvey",
                    ["serverUrl": "https://host01.example.com", "bearerToken": "synthetic-token"]
                ) as? [String: Any]
            XCTAssertEqual(response?["ok"] as? Bool, false)
            XCTAssertEqual(response?["message"] as? String, "FieldSurvey requires an iPhone or iPad with LiDAR")
        }
    #else
        func testStartSurveyOnLidarDeviceAnswersNotImplementedWithoutAwaitingPermission() {
            let capability = invoke("checkCapability") as? [String: Any]
            guard (capability?["supported"] as? Bool) == true else { return }
            let error =
                invoke(
                    "startSurvey",
                    ["serverUrl": "https://host01.example.com", "bearerToken": "synthetic-token"]
                ) as? FlutterError
            XCTAssertEqual(error?.code, "not_implemented")
        }
    #endif
}
