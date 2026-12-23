package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpRequest.Method
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import java.io.IOException
import java.net.URI
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/**
 * The live part of an installation. It gives one relay to all who ask for the same camera, and records what no
 * correct app does in [violations].
 */
class FakeCameraServer : HttpTransport {
    class Relay(val camera: String) {
        var isOpen = true
        var questions = 0
        val viewers = mutableMapOf<String, Boolean>()
    }

    val violations = mutableListOf<String>()
    val relays = mutableListOf<Relay>()

    /** Every request, such as "POST /api/camera-relay-sessions". */
    val sent = mutableListOf<String>()
    val bodies = mutableListOf<String>()

    /** How many sessions the user may have, with [elsewhere] of them on other devices. Null for a server without it. */
    var limit: Int? = null
    var elsewhere = 0

    /** How long the next requests take on their way, there and back. The last one stays. */
    val delays = ArrayDeque<Long>()

    /** A relay is ready after this many questions. */
    var questionsUntilReady = 0

    /** Answers in place of the server. Throws when the request is lost. */
    var instead: (request: String) -> HttpResponse? = { null }

    val open: Int
        get() = relays.count { it.isOpen }

    override suspend fun send(request: HttpRequest): HttpResponse {
        val name = "${request.method} ${URI(request.url).path}"
        val wait = if (delays.size > 1) delays.removeFirst() else delays.firstOrNull() ?: 0
        sent += name
        request.body?.let { bodies += it.decodeToString() }
        delay(wait)
        val answer = instead(name) ?: answer(request.method, name.substringAfter(' '), request.body)
        delay(wait)
        return answer
    }

    /** No route to the server. */
    fun lost(): HttpResponse = throw IOException("no route")

    private fun answer(method: Method, path: String, body: ByteArray?): HttpResponse {
        val parts = path.substringAfter("/api/camera-relay-sessions", "").split("/").drop(1)
        val relay = parts.firstOrNull()?.let { relays[it.removePrefix("relay-").toInt()] }
        val viewer = parts.getOrNull(3)
        return when {
            path == "/api/camera-live-budget" -> budget()
            relay == null -> open(checkNotNull(body).decodeToString())
            parts.size == 1 -> json(200, session(relay))
            parts[1] == "close" -> close(relay)
            viewer == null -> addViewer(relay)
            method == Method.DELETE -> closeViewer(relay, viewer)
            method == Method.GET -> json(200, """{"data":{"ice_gathering_state":"complete"}}""")
            else -> json(200, "{}")
        }
    }

    private fun budget(): HttpResponse {
        val limit = limit ?: return json(404, """{"error":"not_found"}""")
        val used = open + elsewhere
        return json(200, """{"data":{"limit":$limit,"in_use":$used,"available":${maxOf(0, limit - used)}}}""")
    }

    private fun open(body: String): HttpResponse {
        val camera = Json.parseToJsonElement(body).jsonObject.getValue("camera_source_id").jsonPrimitive.content
        if (relays.any { it.isOpen && it.camera == camera }) violations += "$camera opened twice"
        val relay = Relay(camera).also(relays::add)
        if (open > MOST) violations += "$open relays open"
        limit?.let { if (open + elsewhere > it) violations += "${open + elsewhere} of $it sessions" }
        return json(201, session(relay))
    }

    private fun session(relay: Relay): String {
        val state = if (!relay.isOpen) {
            "closed"
        } else if (relay.questions++ < questionsUntilReady) {
            "pending"
        } else {
            "ready"
        }
        return """{"data":{"id":"relay-${relays.indexOf(relay)}","playback_state":"$state","webrtc_enabled":true}}"""
    }

    private fun addViewer(relay: Relay): HttpResponse {
        if (!relay.isOpen) violations += "a viewer for a closed relay"
        val id = "viewer-${relay.viewers.size}"
        relay.viewers[id] = true
        return json(
            201,
            """{"data":{"viewer_session_id":"$id","offer_sdp":"v=0","ice_servers":[],
                "remote_ice_candidates":[],"ice_gathering_state":"gathering"}}""",
        )
    }

    private fun closeViewer(relay: Relay, id: String): HttpResponse {
        if (relay.viewers.put(id, false) != true) violations += "$id closed twice"
        return json(200, "{}")
    }

    private fun close(relay: Relay): HttpResponse {
        if (!relay.isOpen) violations += "${relay.camera} closed twice"
        if (relay.viewers.containsValue(true)) violations += "${relay.camera} closed before its viewer"
        relay.isOpen = false
        return json(200, "{}")
    }

    companion object {
        /** The most that a phone may have open. */
        private const val MOST = 4

        fun json(status: Int, text: String, headers: Map<String, String> = emptyMap()) =
            HttpResponse(status, headers, text.toByteArray())
    }
}
