package com.serviceradar.mobile.cameras

import org.junit.Assert.assertEquals
import org.junit.Test

class SignallingTest {
    /** One bad entry must not cost the connection. WebRTC gives up on an address that it cannot read. */
    @Test
    fun entriesThatWebRtcCannotUseAreLeftOut() {
        val offer = LiveOffer.decode(
            """{"data":{"viewer_session_id":"viewer-1","offer_sdp":"v=0","ice_servers":[
                {"urls":"stun:stun.example.com:3478"},{"urls":["https://turn.example.com",7]},"turn:",{},
                {"urls":["turns:turn.example.com:5349","turn: x"],"username":"example-user","credential":"example"}],
                "remote_ice_candidates":[{"candidate":""},7,{"candidate":"candidate:1","sdpMLineIndex":"0"}]}}"""
                .toByteArray(),
        )
        assertEquals(
            listOf(listOf("stun:stun.example.com:3478"), listOf("turns:turn.example.com:5349")),
            offer.iceServers.map { it.urls },
        )
        assertEquals(RemoteCandidates(listOf(IceCandidate("candidate:1", null, null)), false), offer.candidates)
    }

    @Test
    fun anUnknownStateOfARelayIsNotTheEnd() {
        val relay = Relay.decode("""{"data":{"id":"relay-1","playback_state":"warming"}}""".toByteArray())
        assertEquals(Relay.State.PENDING, relay.state)
    }
}
