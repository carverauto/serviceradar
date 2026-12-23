package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException

/** The answers that open a live camera decode or are refused, and WebRTC gets only addresses it can read. */
object SignallingFuzz {
    @JvmStatic
    fun fuzzerTestOneInput(data: ByteArray) {
        decode { check(Relay.decode(data).id.isNotEmpty()) }
        decode { LiveBudget.decode(data) }
        decode { check(RemoteCandidates.decode(data).found.all { it.candidate.isNotEmpty() }) }
        decode {
            val offer = LiveOffer.decode(data)
            check(offer.viewer.isNotEmpty() && offer.sdp.isNotEmpty())
            for (url in offer.iceServers.flatMap { it.urls }) {
                check(url.substringBefore(':') in setOf("stun", "stuns", "turn", "turns") && ' ' !in url)
            }
        }
    }

    private fun decode(read: () -> Unit) = try {
        read()
    } catch (_: ApiException.Unexpected) {
        // Another document.
    }
}
