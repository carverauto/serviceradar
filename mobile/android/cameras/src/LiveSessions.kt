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
 * Marks the requests of a live session. They are sent also while the app is locked or off the screen: a user who
 * leaves at any moment must not leave a session open.
 */
object LiveRequest : CoroutineContext.Element, CoroutineContext.Key<LiveRequest> {
    override val key
        get() = this
}

/**
 * The live sessions of the app on one installation. It opens no more than the phone can decode, and closes each one
 * once, also one that opens after the user has left. No session begins before [awaitOpen] returns, which waits while
 * the app is locked.
 *
 * Call it only from the thread that [scope] runs on, which must outlive every screen.
 */
class LiveSessions(
    private val session: Session,
    private val answers: Answers,
    scope: CoroutineScope,
    private val awaitOpen: suspend () -> Unit,
) {
    private val work = CoroutineScope(scope.coroutineContext + SupervisorJob(scope.coroutineContext.job))
    private val room = Semaphore(MAX_SESSIONS)

    /** The server gives the same relay to all who ask for a camera, so the next one waits until it is closed. */
    private val turns = mutableMapOf<String, Mutex>()

    internal fun launch(block: suspend CoroutineScope.() -> Unit): Job = work.launch(block = block)

    /** Gives up all live cameras and waits until the server knows, but not long. */
    suspend fun closeAll() {
        val open = work.coroutineContext.job.children.toList()
        open.forEach { it.cancel() }
        withTimeoutOrNull(CLOSE_MILLIS) { open.joinAll() }
    }

    /**
     * Opens a relay when there is room, and closes it when [use] is over. [begin] is called right before, and [onBusy]
     * with the seconds for which the server wants no request.
     */
    internal suspend fun watch(
        camera: String,
        begin: () -> Tile,
        onBusy: (seconds: Long) -> Unit,
        use: suspend (LiveSession) -> Unit,
    ) {
        turns.getOrPut(camera, ::Mutex).withLock {
            room.withPermit {
                awaitOpen()
                var opened: LiveSession? = null
                try {
                    withContext(NonCancellable) { opened = LiveSession(open(camera, begin()), onBusy) }
                    currentCoroutineContext().ensureActive()
                    opened?.let { use(it) }
                } finally {
                    withContext(NonCancellable) { opened?.close() }
                }
            }
        }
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
        return ask(Method.POST, RELAYS, body) {
            if (it.status == NOT_FOUND) throw LiveOver(LiveState.Ended(LiveText.NOT_OPENED))
            Relay.decode(accepted(it))
        }
    }

    /** A relay the app has opened, with at most one viewer. */
    internal inner class LiveSession(private var relay: Relay, private val onBusy: (seconds: Long) -> Unit) {
        private val path = pathOf(RELAYS, relay.id).value
        private var viewer: String? = null

        /** @throws LiveOver when live view is off, or the camera does not send. */
        suspend fun awaitReady() {
            val polls = Polls(onBusy)
            while (true) {
                if (!relay.isLiveOn) throw LiveOver(LiveState.Off)
                if (relay.state == Relay.State.READY) return
                if (relay.state == Relay.State.OVER) throw over(relay.failure)
                polls.pause()
                relay = polls.get(path) { Relay.decode(accepted(it)) } ?: relay
            }
        }

        suspend fun offer(): LiveOffer {
            val polls = Polls(onBusy)
            while (true) {
                withContext(NonCancellable) {
                    val answer = polls.answer { ask(Method.POST, "$path/webrtc/session", NO_FIELDS) { it } }
                    if (answer == null || parseObject(answer.body)?.string("error") in EARLY) {
                        null
                    } else {
                        val offer = LiveOffer.decode(accepted(answer))
                        offer.also { viewer = pathOf("$path/webrtc/session", it.viewer).value }
                    }
                }?.let { return it }
                polls.pause()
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
            val polls = Polls(onBusy)
            var candidates = offer.candidates
            use(candidates.found)
            while (!candidates.isComplete) {
                polls.pause()
                candidates = polls.get("$viewer") { RemoteCandidates.decode(it.bodyIfDone()) } ?: continue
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

    /** Requests that ask again and again whether something is there, each after a longer pause. */
    private inner class Polls(private val onBusy: (seconds: Long) -> Unit) {
        private var next = FIRST_POLL_MILLIS

        /** What the server asked for with its last answer. */
        private var retryAfterSeconds: Long? = null
            set(value) {
                field = value
                value?.let(onBusy)
            }

        suspend fun pause() {
            delay(maxOf(next, (retryAfterSeconds ?: 0) * MILLIS))
            retryAfterSeconds = null
            next = minOf(2 * next, LAST_POLL_MILLIS)
        }

        /** Null when the server is busy, also when that is so for a new token. */
        suspend fun answer(request: suspend () -> HttpResponse): HttpResponse? = try {
            val answer = request()
            retryAfterSeconds = answer.retryAfterSeconds
            answer.takeUnless { it.isBusy }
        } catch (e: ApiException.ServerUnavailable) {
            retryAfterSeconds = e.retryAfterSeconds
            null
        }

        /** Null when the server cannot be reached at the moment. The next try may get through. */
        suspend fun <T : Any> get(path: String, decode: (HttpResponse) -> T): T? = try {
            ask(Method.GET, path, null, decode)
        } catch (_: ApiException.Offline) {
            null
        } catch (e: ApiException.ServerUnavailable) {
            retryAfterSeconds = e.retryAfterSeconds
            null
        }
    }

    private suspend fun <T> ask(
        method: Method,
        path: String,
        body: JsonObject? = null,
        decode: (HttpResponse) -> T,
    ): T {
        val known = checkNotNull(ServerPath.parse(path)) { "not a path" }
        val call = ApiCall(method, known, body = body)
        return answers.read(decode) { withContext(LiveRequest) { session.answer(call) } }
    }

    /** The body of a success. A refusal that another try cannot change is a [LiveOver]. */
    private fun accepted(response: HttpResponse): ByteArray {
        if (response.status == FORBIDDEN) throw LiveOver(LiveState.Ended(LiveText.NOT_OPENED))
        if (response.status in REFUSALS) {
            val answer = parseObject(response.body)
            throw over(answer?.string("error"), answer?.string("message"))
        }
        return response.bodyIfDone()
    }

    private fun over(reason: String?, message: String? = null): Exception = when {
        reason == "agent_offline" -> LiveOver(LiveState.Ended(LiveText.AGENT_OFFLINE))
        !message.isNullOrBlank() -> LiveOver(LiveState.Ended(message))
        else -> ApiException.Unexpected(null)
    }

    private companion object {
        /** A phone decodes no more at once. */
        const val MAX_SESSIONS = 4
        const val RELAYS = "/api/camera-relay-sessions"
        const val FIRST_POLL_MILLIS = 500L
        const val LAST_POLL_MILLIS = 2_000L
        const val MILLIS = 1_000L
        const val CLOSE_TRIES = 2
        const val CLOSE_MILLIS = 5_000L
        const val FORBIDDEN = 403
        const val NOT_FOUND = 404
        val SUCCESS = 200..299
        val REFUSALS = setOf(409, 422)

        /** The relay is ready, but the part of the server that sends the video does not know it yet. */
        val EARLY = setOf("relay_session_activating", "relay_session_not_found")
        val NO_FIELDS = JsonObject(emptyMap())
    }
}
