import Foundation
import ServiceRadarCameras
import ServiceRadarCore

/// The live cameras of the installations, and the phone's side of them. The picture is there at once.
@MainActor final class FakeLive {
    /// The hosts with a relay that is open, one entry for each.
    private(set) var open: [String] = []
    /// Called for each relay that the app opens.
    var onOpening: @MainActor () -> Void = {}

    var media: CameraMedia {
        CameraMedia(connect: { _, onEvent in Connection(onEvent) }, play: { _ in Player() })
    }

    /// Nil for a request to another part of the installation.
    func answer(_ request: HTTPRequest, from host: String) -> HTTPResponse? {
        let path = request.url.path
        guard path.hasPrefix("/api/camera-relay-sessions") else { return nil }
        if path.hasSuffix("/close") {
            if let relay = open.firstIndex(of: host) { open.remove(at: relay) }
        } else if path.hasSuffix("/webrtc/session") {
            return json(
                """
                {"data":{"viewer_session_id":"viewer","offer_sdp":"v=0","ice_gathering_state":"complete"}}
                """)
        } else if path == "/api/camera-relay-sessions" {
            onOpening()
            open.append(host)
            return json(#"{"data":{"id":"relay","playback_state":"ready"}}"#)
        }
        return json("{}")
    }

    private func json(_ text: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: Data(text.utf8))
    }

    private final class Connection: LiveConnection {
        private let onEvent: @MainActor (LiveEvent) -> Void

        init(_ onEvent: @escaping @MainActor (LiveEvent) -> Void) { self.onEvent = onEvent }

        func answer(offer: String) async throws -> String {
            onEvent(.firstFrame)
            return "v=0"
        }

        func addRemoteCandidates(_ candidates: [IceCandidate]) {}
        func close() {}
    }

    private final class Player: RecordingPlayer {
        let position: TimeInterval = 0
        func open(_ playlist: URL, at position: TimeInterval) {}
        func prepareNext(_ playlist: URL) {}
        func play() {}
        func pause() {}
        func seek(to position: TimeInterval) {}
        func close() {}
    }
}
