import Foundation

public enum RecordingState: Sendable {
    /// Waits for video. It goes on by itself.
    case loading
    case playing
    case paused
    /// At the end, and no next playlist was there in time.
    case ended
}

public enum RecordingFailure: Error {
    /// The installation refuses the ticket in the playlist's address (HTTP 403).
    case refused
    /// The installation did not answer, or cannot at the moment.
    case unreachable
    /// The recording is missing or damaged, or this phone cannot play it.
    case unplayable
}

public enum RecordingEvent: Equatable, Sendable {
    case state(RecordingState)
    /// The prepared playlist is now the current one, and positions count from its start.
    case nextStarted
    /// Playing stopped. The position stays, so a new playlist can go on from there.
    case failed(RecordingFailure)
}
