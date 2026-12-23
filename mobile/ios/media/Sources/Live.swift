/// A server that helps the phone and the installation to reach each other.
public struct IceServer: Sendable, CustomStringConvertible {
    public let urls: [String]
    public let username: String?
    public let credential: String?

    public init(urls: [String], username: String?, credential: String?) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }

    /// Without the password.
    public var description: String { "IceServer(\(urls))" }
}

/// A network address of one side, in the fields the server's signalling uses.
public struct IceCandidate: Hashable, Sendable {
    public let candidate: String
    public let sdpMid: String?
    public let sdpMLineIndex: Int?

    public init(candidate: String, sdpMid: String?, sdpMLineIndex: Int?) {
        self.candidate = candidate
        self.sdpMid = sdpMid
        self.sdpMLineIndex = sdpMLineIndex
    }
}

public enum LiveState: Sendable {
    case connecting
    case connected
    /// Nothing arrives at the moment. It becomes connected again by itself, or failed.
    case interrupted
    /// Over. A new viewer is needed.
    case failed
}

public enum LiveEvent: Equatable, Sendable {
    case state(LiveState)
    /// An address of this phone, for the server.
    case localCandidate(IceCandidate)
    /// The first picture arrived and could be decoded.
    case firstFrame
}

/// The offer cannot be answered, or the viewer was closed meanwhile.
public struct LiveViewerError: Error {
    public let reason: String
}
