import Foundation
import ServiceRadarCore
import Testing

@testable import ServiceRadarCameras

/// The answers that open a live camera, as the server's own code makes them.
@Suite struct SignallingTests {
    @Test func aViewerHasTheOfferAndTheAddresses() throws {
        let viewer = try Viewer(document: contract("camera_webrtc_session"))
        #expect(viewer.offer.hasPrefix("v=0\r\n"))
        #expect(!viewer.iceServers.isEmpty && viewer.iceServers.allSatisfy { !$0.urls.isEmpty })
        #expect(!viewer.id.isEmpty)
    }

    @Test func leavesOutWhatWebRTCCannotRead() throws {
        let document = """
            {"data":{"viewer_session_id":"viewer-1","offer_sdp":"v=0","ice_servers":[
              {"urls":["http://host01.example.com","turn:host01.example.com:3478"],"username":"u","credential":"c"},
              {"urls":["stun:a b"]},{"urls":7},7],
             "remote_ice_candidates":[{"candidate":""},7,{"candidate":"candidate:1","sdpMid":"0","sdpMLineIndex":0}],
             "ice_gathering_state":"complete"}}
            """
        let viewer = try Viewer(document: Data(document.utf8))
        #expect(
            viewer.iceServers == [
                IceServer(urls: ["turn:host01.example.com:3478"], username: "u", credential: "c")
            ])
        #expect(viewer.remote.candidates.map(\.candidate) == ["candidate:1"] && viewer.remote.isComplete)
    }

    @Test(arguments: [
        ("ready", Relay.State.ready), ("failed", .failed), ("closing", .closing),
        // From a newer server. The app waits, and gives up after a while.
        ("warming_up", .pending),
    ])
    func aRelayWithAStateThatIsNotKnownIsPending(name: String, state: Relay.State) throws {
        let relay = try Relay(document: Data(#"{"data":{"id":"relay-1","playback_state":"\#(name)"}}"#.utf8))
        #expect(relay.state == state && relay.hasLiveView)
    }

    /// The ticket goes to the player, which must not send it anywhere else.
    @Test(arguments: ["https://host02.example.com/x.m3u8?media_token=t", "//host02.example.com/x.m3u8", "x.m3u8", ""])
    func aPlaylistIsOnTheInstallation(path: String) {
        let document = Data(#"{"data":{"playlist_path":"\#(path)","from_us":0}}"#.utf8)
        #expect(throws: APIError.unexpected(status: nil)) { try Playback(document: document, at: host01) }
    }
}
