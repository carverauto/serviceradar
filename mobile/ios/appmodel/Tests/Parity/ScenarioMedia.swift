import Foundation
import ServiceRadarCameras

/// Stands in for WebRTC and for the player.
@MainActor final class ScenarioMedia {
    private(set) var connection: ScenarioConnection?
    private(set) var player: ScenarioPlayer?
    /// How long each playlist is, by its address without the installation.
    var lengths: [String: TimeInterval] = [:]

    nonisolated init() {}

    var media: CameraMedia {
        CameraMedia(
            connect: { _, onEvent in
                let connection = ScenarioConnection(onEvent)
                self.connection = connection
                return connection
            },
            play: { onEvent in
                let player = ScenarioPlayer(onEvent) { self.lengths["\($0.path)?\($0.query() ?? "")"] ?? 0 }
                self.player = player
                return player
            })
    }
}

@MainActor final class ScenarioConnection: LiveConnection {
    private static let sdp =
        [
            "v=0", "o=- 2 2 IN IP4 127.0.0.1", "s=-", "t=0 0", "a=group:BUNDLE 0", "m=video 9 UDP/TLS/RTP/SAVPF 96",
            "c=IN IP4 0.0.0.0", "a=mid:0", "a=recvonly", "a=ice-ufrag:phon", "a=ice-pwd:phoneexampleexample00001",
            "a=fingerprint:sha-256 " + Array(repeating: "CD", count: 32).joined(separator: ":"), "a=setup:active",
            "a=rtcp-mux", "a=rtpmap:96 H264/90000",
        ].joined(separator: "\r\n") + "\r\n"

    private let onEvent: @MainActor (LiveEvent) -> Void
    private var isClosed = false

    init(_ onEvent: @escaping @MainActor (LiveEvent) -> Void) { self.onEvent = onEvent }

    func happen(_ event: LiveEvent) {
        if !isClosed { onEvent(event) }
    }

    func answer(offer: String) async throws -> String {
        happen(
            .localCandidate(
                IceCandidate(
                    candidate: "candidate:1 1 udp 2130706431 192.0.2.20 50000 typ host", sdpMid: "0", sdpMLineIndex: 0))
        )
        return Self.sdp
    }

    func addRemoteCandidates(_ candidates: [IceCandidate]) {}
    func close() { isClosed = true }
}

@MainActor final class ScenarioPlayer: RecordingPlayer {
    private(set) var position: TimeInterval = 0
    private var playlist: URL?
    private var next: URL?
    private var wantsToPlay = false
    private let length: @MainActor (URL) -> TimeInterval
    private let onEvent: @MainActor (PlayerEvent) -> Void

    init(_ onEvent: @escaping @MainActor (PlayerEvent) -> Void, length: @escaping @MainActor (URL) -> TimeInterval) {
        self.onEvent = onEvent
        self.length = length
    }

    func open(_ playlist: URL, at position: TimeInterval) {
        (self.playlist, self.position, next) = (playlist, position, nil)
        onEvent(.loading)
        tell()
    }

    func prepareNext(_ playlist: URL) { next = playlist }

    func play() {
        wantsToPlay = true
        tell()
    }

    func pause() {
        wantsToPlay = false
        tell()
    }

    func seek(to position: TimeInterval) { self.position = position }
    func close() { playlist = nil }

    private func tell() {
        if playlist != nil { onEvent(wantsToPlay ? .playing : .paused) }
    }

    func fail(_ failure: PlayerFailure) {
        playlist = nil
        onEvent(.failed(failure))
    }

    func play(for seconds: TimeInterval) {
        guard wantsToPlay, let playlist else { return }
        position += seconds
        let rest = position - length(playlist)
        guard rest >= 0 else { return }
        if let next {
            (self.playlist, position, self.next) = (next, rest, nil)
            onEvent(.nextStarted)
        } else {
            position = length(playlist)
            onEvent(.ended)
        }
    }
}
