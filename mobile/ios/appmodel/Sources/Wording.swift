import Foundation
import ServiceRadarCore

extension AppFailure {
    public var title: String {
        switch self {
        case .notServiceRadar: "Not a ServiceRadar installation"
        case .appTooOld: "Update this app"
        case .serverTooOld: "The installation needs an update"
        case .signInUnavailable: "App sign-in is not available"
        case .offline: "No connection"
        case .untrustedCertificate: "Certificate not trusted"
        case .serverUnavailable: "Not available right now"
        case .notAllowed: "No access"
        case .storageUnavailable: "Storage not available"
        case .savedListUnreadable: "Saved installations cannot be read"
        case .unexpectedAnswer: "Unexpected answer"
        }
    }

    /// What happened at the installation with this name, and what the user can do.
    public func message(for name: String) -> String {
        switch self {
        case .notServiceRadar: "\(name) did not answer as a ServiceRadar installation. Check the address."
        case .appTooOld: "\(name) is newer than this app supports. Update the app, then try again."
        case .serverTooOld: "\(name) is older than this app supports. Ask its administrator to update it."
        case .signInUnavailable(.passiveProxy):
            "\(name) is behind a gateway that signs users in and blocks the app. Use it in the browser."
        case .signInUnavailable(.other): "\(name) does not allow sign-in from the app. Use it in the browser."
        case .offline: "\(name) cannot be reached. Check your connection, then try again."
        case .untrustedCertificate:
            "This device does not trust the certificate of \(name). If your organization issues its own "
                + "certificates, install its certificate authority on this device."
        case .serverUnavailable(nil): "\(name) cannot answer right now. Try again in a moment."
        case .serverUnavailable(let seconds?): "\(name) cannot answer right now. Try again in \(Self.wait(seconds))."
        case .notAllowed: "Your account may not use the app on \(name). Ask its administrator for access."
        case .storageUnavailable:
            "The app could not use this device's protected storage. Unlock the device, then try again."
        case .savedListUnreadable:
            "Try again, or start over. Starting over removes all installations from this device and signs you out of them."
        case .unexpectedAnswer: "\(name) sent an answer this app does not understand. Try again later."
        }
    }

    private static func wait(_ seconds: TimeInterval) -> String {
        if seconds <= 60 { return "a minute" }
        return "\(Int((seconds / 60).rounded(.up))) minutes"
    }
}

extension APIError {
    /// Why a screen of the installation with this name could not load or change something.
    /// `query` is what the server was asked.
    public func message(for name: String, query: String = "") -> String {
        switch self {
        case .rejected("starrocks_required"):
            query.split(separator: " ").contains { $0 == "in:flows" || $0 == "in:attributed_flows" }
                ? "This installation keeps no flows." : "This installation does not keep this data."
        case .rejected(let reason?): reason
        case .rejected(nil): "\(name) did not accept the request."
        case .forbidden: "Your account may not see this. Ask an administrator of \(name) for access."
        case .notFound: "This is no longer on \(name). It may have been moved or deleted."
        case .sessionEnded: SignInNotice.sessionEnded.message
        default: AppFailure(self).message(for: name)
        }
    }
}

extension SignInNotice {
    public var message: String {
        switch self {
        case .sessionEnded:
            "Your session ended. It reached its time limit, or it was ended on the installation. Sign in again."
        case .notAccepted: "The sign-in was not accepted. Try again."
        case .noBrowser: "The sign-in page could not be opened. Try again."
        }
    }
}

extension InstallationAddress.ParseError {
    public var message: String {
        switch self {
        case .empty: "Enter the address of your installation."
        case .insecureScheme: "The address must start with https://."
        case .embeddedCredentials: "Enter the address without a user name or password."
        case .invalid: "This is not a valid address."
        }
    }
}

extension AppState.Step {
    /// The installation the step was for.
    public var name: String {
        switch self {
        case .start: "This device"
        case .check(let address): address.name
        case .open(let installation), .signOut(let installation): installation.name
        }
    }
}
