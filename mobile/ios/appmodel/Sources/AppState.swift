import Foundation
import ServiceRadarCore

/// The screen the app is on.
public enum AppState: Equatable, Sendable {
    case starting
    /// The user enters an address.
    case connect
    case checking(InstallationAddress)
    case signIn(Installation, SignInNotice?)
    case signingIn(Installation)
    case loading(Installation)
    case ready(Installation, Bootstrap)
    case signingOut(Installation)
    case failed(AppFailure, during: Step)

    /// What failed, and so what a retry repeats.
    public enum Step: Equatable, Sendable {
        case start
        case check(InstallationAddress)
        case open(Installation)
        case signOut(Installation)
    }

    /// During sign-in, the displayed installation may differ from the active saved one.
    public var installation: Installation? {
        switch self {
        case .starting, .connect, .checking, .failed(_, during: .start), .failed(_, during: .check): nil
        case .signIn(let installation, _), .signingIn(let installation), .loading(let installation),
            .ready(let installation, _), .signingOut(let installation), .failed(_, during: .open(let installation)),
            .failed(_, during: .signOut(let installation)):
            installation
        }
    }
}

/// Why the user is asked to sign in, when it is not simply the next step.
public enum SignInNotice: Equatable, Sendable {
    case sessionEnded
    /// The installation said no, or the browser's answer was not for this sign-in.
    case notAccepted
    case noBrowser
}

public enum AppFailure: Error, Equatable {
    case notServiceRadar
    case appTooOld
    case serverTooOld
    case signInUnavailable(Discovery.UnavailableReason)
    case offline
    case untrustedCertificate
    case serverUnavailable(retryAfter: TimeInterval?)
    /// The installation knows the user but does not let them use the app.
    case notAllowed
    /// The device refused to read, write or delete what the app stores.
    case storageUnavailable
    /// The list of saved installations is damaged, or a newer app wrote it.
    case savedListUnreadable
    case unexpectedAnswer

    init(_ error: any Error) {
        switch error {
        case let failure as AppFailure: self = failure
        case DiscoveryError.unreachable(let reason): self.init(reason)
        case DiscoveryError.notServiceRadar: self = .notServiceRadar
        case DiscoveryError.incompatible(.appTooOld), APIError.incompatible(.appTooOld): self = .appTooOld
        case DiscoveryError.incompatible(.serverTooOld), APIError.incompatible(.serverTooOld): self = .serverTooOld
        // Nobody waits for a request the app cancelled, so this one was cancelled by the system.
        case APIError.offline, APIError.cancelled: self = .offline
        case APIError.untrustedCertificate: self = .untrustedCertificate
        case APIError.serverUnavailable(let retryAfter): self = .serverUnavailable(retryAfter: retryAfter)
        case APIError.storageUnavailable: self = .storageUnavailable
        case APIError.forbidden: self = .notAllowed
        case is APIError: self = .unexpectedAnswer
        // The rest comes from the storage of the device.
        default: self = .storageUnavailable
        }
    }
}
