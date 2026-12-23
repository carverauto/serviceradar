import Foundation

@testable import ServiceRadarCameras

/// Stands in for WebRTC and for the player.
@MainActor final class FakeMedia {
    private(set) var connections: [FakeConnection] = []
    private(set) var players: [FakePlayer] = []
    /// The phone cannot make sense of the offer.
    var isBroken = false
    /// How many addresses the phone finds.
    var candidates = 0

    nonisolated init() {}

    var media: CameraMedia {
        CameraMedia(
            connect: { _, onEvent in
                let connection = FakeConnection(self, onEvent)
                self.connections.append(connection)
                return connection
            },
            play: { onEvent in
                let player = FakePlayer(onEvent)
                self.players.append(player)
                return player
            })
    }
}

@MainActor final class FakeConnection: LiveConnection {
    struct Broken: Error {}

    private(set) var closes = 0
    private let media: FakeMedia
    private let onEvent: @MainActor (LiveEvent) -> Void

    init(_ media: FakeMedia, _ onEvent: @escaping @MainActor (LiveEvent) -> Void) {
        self.media = media
        self.onEvent = onEvent
    }

    /// Also after the end, because the real one works on threads of its own.
    func happen(_ event: LiveEvent) { onEvent(event) }

    func answer(offer: String) async throws -> String {
        if media.isBroken { throw Broken() }
        for number in 0..<media.candidates {
            happen(.localCandidate(IceCandidate(candidate: "candidate:\(number)", sdpMid: "0", sdpMLineIndex: 0)))
        }
        return "v=0"
    }

    func addRemoteCandidates(_ candidates: [IceCandidate]) {}
    func close() { closes += 1 }
}

/// Records what it is asked to do. The test says what happens.
@MainActor final class FakePlayer: RecordingPlayer {
    var position: TimeInterval = 0
    private(set) var opened: [String] = []
    private(set) var prepared: [String] = []
    private(set) var isPlaying = false
    private(set) var isClosed = false
    /// Without it the player keeps loading.
    var hasVideo = true
    private let onEvent: @MainActor (PlayerEvent) -> Void

    init(_ onEvent: @escaping @MainActor (PlayerEvent) -> Void) { self.onEvent = onEvent }

    func happen(_ event: PlayerEvent) { onEvent(event) }

    func open(_ playlist: URL, at position: TimeInterval) {
        opened.append(playlist.query() ?? "")
        self.position = position
        onEvent(.loading)
    }

    func prepareNext(_ playlist: URL) { prepared.append(playlist.query() ?? "") }

    func play() {
        isPlaying = true
        if hasVideo { onEvent(.playing) }
    }

    func pause() {
        isPlaying = false
        if hasVideo { onEvent(.paused) }
    }

    func seek(to position: TimeInterval) { self.position = position }
    func close() { isClosed = true }
}
