package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.boolean
import com.serviceradar.mobile.core.int
import com.serviceradar.mobile.core.long
import com.serviceradar.mobile.core.parseObject
import com.serviceradar.mobile.core.string
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** The connection between the installation and a camera, which viewers share. */
data class Relay(val id: String, val state: State, val isLiveOn: Boolean, val failure: String?) {
    enum class State {
        PENDING,
        READY,

        /** Closed, or never opened. */
        OVER,
    }

    companion object {
        /** @throws ApiException.Unexpected when [body] is not a relay session. */
        fun decode(body: ByteArray): Relay {
            val data = data(body)
            val state = when (data.string("playback_state")) {
                "ready" -> State.READY

                "closing", "closed", "failed" -> State.OVER

                // An app that waits gives up after a while.
                else -> State.PENDING
            }
            return Relay(id(data, "id"), state, data.boolean("webrtc_enabled") != false, data.string("failure_reason"))
        }
    }
}

/** What the installation offers a viewer. It has no `toString`: the ICE servers hold passwords. */
class LiveOffer private constructor(
    val viewer: String,
    val sdp: String,
    val iceServers: List<IceServer>,
    val candidates: RemoteCandidates,
) {
    companion object {
        private val ICE_URL = Regex("(stuns?|turns?):[!-~]+")

        /** @throws ApiException.Unexpected when [body] is not a viewer session with an offer. */
        fun decode(body: ByteArray): LiveOffer {
            val data = data(body)
            return LiveOffer(
                viewer = id(data, "viewer_session_id"),
                sdp = id(data, "offer_sdp"),
                iceServers = objects(data["ice_servers"]).mapNotNull(::iceServer),
                candidates = RemoteCandidates.of(data),
            )
        }

        /** Returns null for one that WebRTC could not use. The connection may work without it. */
        private fun iceServer(entry: JsonObject): IceServer? {
            val urls = entry["urls"].let { it as? JsonArray ?: listOfNotNull(it) }
                .mapNotNull { url -> (url as? JsonPrimitive)?.takeIf { it.isString }?.content }
                .filter(ICE_URL::matches)
            return if (urls.isEmpty()) null else IceServer(urls, entry.string("username"), entry.string("credential"))
        }
    }
}

/** The addresses of the installation found so far. More follow until the list [isComplete]. */
data class RemoteCandidates(val found: List<IceCandidate>, val isComplete: Boolean) {
    companion object {
        /** @throws ApiException.Unexpected when [body] is not a viewer session. */
        fun decode(body: ByteArray): RemoteCandidates = of(data(body))

        internal fun of(data: JsonObject) = RemoteCandidates(
            objects(data["remote_ice_candidates"]).mapNotNull { entry ->
                val candidate = entry.string("candidate")?.ifEmpty { null } ?: return@mapNotNull null
                IceCandidate(candidate, entry.string("sdpMid"), entry.int("sdpMLineIndex"))
            },
            isComplete = data.string("ice_gathering_state") == "complete",
        )
    }
}

/** How many live cameras the user may open now. */
object LiveBudget {
    /** @throws ApiException.Unexpected when [body] does not say it. */
    fun decode(body: ByteArray): Long = data(body).long("available") ?: throw ApiException.Unexpected(null)
}

internal fun data(body: ByteArray): JsonObject =
    parseObject(body)?.get("data") as? JsonObject ?: throw ApiException.Unexpected(null)

private fun id(data: JsonObject, name: String): String =
    data.string(name)?.ifEmpty { null } ?: throw ApiException.Unexpected(null)

private fun objects(list: JsonElement?): List<JsonObject> =
    (list as? JsonArray).orEmpty().mapNotNull { it as? JsonObject }
