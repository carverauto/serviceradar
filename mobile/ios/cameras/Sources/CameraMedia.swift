import Foundation

// What the app needs from WebRTC and from the player of the system. The app target has the real ones, in the
// words of `ios/media`, and the tests have stand-ins.

/// A server that helps the phone and the installation to reach each other.
public struct IceServer: Equatable, Sendable {
    public let urls: [String]
    public let username: String?
    public let credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }
}

/// A network address of one side.
public struct IceCandidate: Hashable, Codable, Sendable {
    public let candidate: String
    public let sdpMid: String?
    public let sdpMLineIndex: Int?

    public init(candidate: String, sdpMid: String?, sdpMLineIndex: Int?) {
        self.candidate = candidate
        self.sdpMid = sdpMid
        self.sdpMLineIndex = sdpMLineIndex
    }
}

public enum LiveEvent: Equatable, Sendable {
    case connected
    /// The connection is over. One that may still recover by itself is not.
    case failed
    /// An address of this phone, for the server.
    case localCandidate(IceCandidate)
    /// The first picture arrived.
    case firstFrame
}

/// Receives the live video of one camera.
@MainActor public protocol LiveConnection: AnyObject {
    /// Returns the answer to the server's offer. Events can come before it returns.
    func answer(offer: String) async throws -> String
    /// Takes the server's candidates. Those it already had are ignored.
    func addRemoteCandidates(_ candidates: [IceCandidate])
    /// Called once.
    func close()
}

public enum PlayerEvent: Equatable, Sendable {
    /// Waits for video. It goes on by itself.
    case loading
    case playing
    case paused
    /// At the end, and no next playlist was there in time.
    case ended
    /// The prepared playlist is now the current one, and positions count from its start.
    case nextStarted
    /// Stopped. The position stays.
    case failed(PlayerFailure)
}

public enum PlayerFailure: Sendable {
    /// The installation refuses the ticket in the playlist's address.
    case refused
    /// It cannot be reached, or the recording is damaged, or this phone cannot play it.
    case unplayable
}

/// Plays recorded video from HLS playlists. A new one waits until `play`.
@MainActor public protocol RecordingPlayer: AnyObject {
    /// The time in seconds since the start of the current playlist.
    var position: TimeInterval { get }
    /// Loads a playlist in place of everything before.
    func open(_ playlist: URL, at position: TimeInterval)
    /// Plays this one right after the current one.
    func prepareNext(_ playlist: URL)
    func play()
    func pause()
    /// Goes to a time in the current playlist.
    func seek(to position: TimeInterval)
    func close()
}

/// Makes the real things, or their stand-ins.
public struct CameraMedia: Sendable {
    public typealias Connect =
        @MainActor @Sendable (
            [IceServer], _ onEvent: @escaping @MainActor (LiveEvent) -> Void
        ) -> any LiveConnection
    public typealias Play =
        @MainActor @Sendable (
            _ onEvent: @escaping @MainActor (PlayerEvent) -> Void
        ) -> any RecordingPlayer

    let connect: Connect
    let play: Play

    public init(connect: @escaping Connect, play: @escaping Play) {
        self.connect = connect
        self.play = play
    }
}
