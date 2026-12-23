package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiCall
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.HttpRequest.Method
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.ServerPath
import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.core.parseObject
import com.serviceradar.mobile.core.string
import com.serviceradar.mobile.dashboards.Answers
import com.serviceradar.mobile.dashboards.attempt
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.job
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject

/** Live view cannot go on, and [state] says why. */
internal class LiveOver(val state: LiveState) : Exception("$state")

/**
 * Marks the requests that open, keep and close a session. They are sent also while the app is locked or off the
 * screen: a user who leaves at any moment must not leave a session open. The question about the budget comes before
 * each session and has no mark, so none begins then.
 */
object LiveRequest : CoroutineContext.Element, CoroutineContext.Key<LiveRequest> {
    override val key
        get() = this
}

/**
 * The live sessions of the app on one installation. It keeps their number within the limits, and closes each one
 * once, also one that opens after the user has left.
 *
 * Call it only from the thread that [scope] runs on, which must outlive every screen.
 */
class LiveSessions(private val session: Session, private val answers: Answers, scope: CoroutineScope) {
    private val work = CoroutineScope(scope.coroutineContext + SupervisorJob(scope.coroutineContext.job))
    private val room = Semaphore(MAX_SESSIONS)

    /** The server gives the same relay to all who ask for a camera, so the next one waits until it is closed. */
    private val turns = mutableMapOf<String, Mutex>()

    /** Held from the question about the budget until the answer to what it allowed. */
    private val gate = Mutex()

    internal fun launch(block: suspend CoroutineScope.() -> Unit): Job = work.launch(block = block)

    /** Gives up all live cameras and waits until the server knows, but not long. */
    suspend fun closeAll() {
        val open = work.coroutineContext.job.children.toList()
        open.forEach { it.cancel() }
        withTimeoutOrNull(CLOSE_MILLIS) { open.joinAll() }
    }

    /** Opens a relay, and closes it when [use] is over. */
    internal suspend fun watch(camera: String, tile: Tile, use: suspend (LiveSession) -> Unit) {
        turns.getOrPut(camera, ::Mutex).withLock {
            room.withPermit {
                var opened: LiveSession? = null
                try {
                    gate.withLock {
                        if (available() == 0L) throw LiveOver(LiveState.Ended(LiveText.BUDGET_USED))
                        withContext(NonCancellable) { opened = LiveSession(open(camera, tile)) }
                    }
                    currentCoroutineContext().ensureActive()
                    opened?.let { use(it) }
                } finally {
                    withContext(NonCancellable) { opened?.close() }
                }
            }
        }
    }

    /** Null when the server has no budget. */
    private suspend fun available(): Long? = ask(Method.GET, "/api/camera-live-budget", mark = EmptyCoroutineContext) {
        if (it.status == NOT_FOUND) null else LiveBudget.decode(it.bodyIfDone()).coerceAtLeast(0)
    }

    private suspend fun open(camera: String, tile: Tile): Relay {
        val body =
            buildJsonObject {
                put("camera_source_id", camera)
                putJsonObject("tile") {
                    put("width", tile.width)
                    put("height", tile.height)
                }
            }
        return ask(Method.POST, RELAYS, body) { Relay.decode(accepted(it)) }
    }

    /** A relay the app has opened, with at most one viewer. */
    internal inner class LiveSession(private var relay: Relay) {
        private val path = pathOf(RELAYS, relay.id).value
        private var viewer: String? = null

        /** @throws LiveOver when live view is off, or the camera does not send. */
        suspend fun awaitReady() {
            while (true) {
                if (!relay.isLiveOn) throw LiveOver(LiveState.Off)
                if (relay.state == Relay.State.READY) return
                if (relay.state == Relay.State.OVER) throw over(relay.failure)
                delay(POLL_MILLIS)
                relay = poll(path, Relay::decode) ?: relay
            }
        }

        suspend fun offer(): LiveOffer {
            while (true) {
                withContext(NonCancellable) {
                    ask(Method.POST, "$path/webrtc/session", NO_FIELDS) { response ->
                        val isEarly = parseObject(response.body)?.string("error") in EARLY
                        if (isEarly) null else LiveOffer.decode(accepted(response))
                    }?.also { viewer = pathOf("$path/webrtc/session", it.viewer).value }
                }?.let { return it }
                delay(POLL_MILLIS)
            }
        }

        suspend fun answer(sdp: String) =
            ask(Method.POST, "$viewer/answer", buildJsonObject { put("sdp", sdp) }) { accepted(it) }

        suspend fun send(candidates: List<IceCandidate>) {
            val body =
                buildJsonObject {
                    putJsonArray("candidates") {
                        for ((candidate, mid, line) in candidates) {
                            addJsonObject {
                                put("candidate", candidate)
                                put("sdpMid", mid)
                                put("sdpMLineIndex", line)
                            }
                        }
                    }
                }
            // Another candidate may work.
            attempt { ask(Method.POST, "$viewer/candidates", body) {} }
        }

        /** Passes on the addresses of the installation until it has no more. */
        suspend fun followCandidates(offer: LiveOffer, use: (List<IceCandidate>) -> Unit) {
            var candidates = offer.candidates
            use(candidates.found)
            while (!candidates.isComplete) {
                delay(POLL_MILLIS)
                candidates = poll("$viewer", RemoteCandidates::decode) ?: continue
                use(candidates.found)
            }
        }

        /** The viewer first, because the server keeps a relay open as long as it has one. */
        suspend fun close() {
            viewer?.let { end(Method.DELETE, it, null) }
            end(Method.POST, "$path/close", NO_FIELDS)
        }
    }

    /** Tries once more after a failure. Then the session ends when its lease does. */
    private suspend fun end(method: Method, path: String, body: JsonObject?) {
        repeat(CLOSE_TRIES) {
            val isClosed = attempt { ask(method, path, body) { it.status in SUCCESS || it.status == NOT_FOUND } }
            if (isClosed.getOrDefault(false)) return
        }
    }

    /** Null when the server cannot be reached at the moment. The next try may get through. */
    private suspend fun <T : Any> poll(path: String, decode: (ByteArray) -> T): T? = try {
        ask(Method.GET, path) { decode(accepted(it)) }
    } catch (_: ApiException.Offline) {
        null
    } catch (_: ApiException.ServerUnavailable) {
        null
    }

    private suspend fun <T> ask(
        method: Method,
        path: String,
        body: JsonObject? = null,
        mark: CoroutineContext = LiveRequest,
        decode: (HttpResponse) -> T,
    ): T {
        val known = checkNotNull(ServerPath.parse(path)) { "not a path" }
        return answers.read(decode) { withContext(mark) { session.answer(ApiCall(method, known, body = body)) } }
    }

    /** The body of a success. A refusal that says why is a [LiveOver]. */
    private fun accepted(response: HttpResponse): ByteArray {
        if (response.status in REFUSALS) {
            val answer = parseObject(response.body)
            throw over(answer?.string("error"), answer?.string("message"))
        }
        return response.bodyIfDone()
    }

    private fun over(reason: String?, message: String? = null): Exception = when {
        reason == "agent_offline" -> LiveOver(LiveState.Ended(LiveText.AGENT_OFFLINE))
        !message.isNullOrBlank() -> LiveOver(LiveState.Ended(message))
        reason == "live_budget_exhausted" -> LiveOver(LiveState.Ended(LiveText.BUDGET_USED))
        else -> ApiException.Unexpected(null)
    }

    private companion object {
        /** Also when the server allows more. A phone decodes no more at once. */
        const val MAX_SESSIONS = 4
        const val RELAYS = "/api/camera-relay-sessions"
        const val POLL_MILLIS = 500L
        const val CLOSE_TRIES = 2
        const val CLOSE_MILLIS = 5_000L
        const val NOT_FOUND = 404
        val SUCCESS = 200..299
        val REFUSALS = setOf(409, 422)

        /** The relay is ready, but the part of the server that sends the video does not know it yet. */
        val EARLY = setOf("relay_session_activating", "relay_session_not_found")
        val NO_FIELDS = JsonObject(emptyMap())
    }
}
