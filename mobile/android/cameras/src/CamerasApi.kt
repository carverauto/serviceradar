package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiCall
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.HttpRequest.Method
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.ServerPath
import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.core.bodyIfOk
import com.serviceradar.mobile.core.parseObject
import com.serviceradar.mobile.core.string
import com.serviceradar.mobile.dashboards.Answers
import com.serviceradar.mobile.dashboards.WebPath
import java.time.Duration
import java.time.Instant
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** @throws ApiException.Unexpected when [id] is not one, because it could lead to another path. */
internal fun pathOf(before: String, id: String, after: String = ""): ServerPath =
    if (WebPath.isId(id)) checkNotNull(ServerPath.parse("$before/$id$after")) else throw ApiException.Unexpected(null)

private const val CREATED = 201

/** Also takes the answer to a request that made something. */
internal fun HttpResponse.bodyIfDone(): ByteArray = if (status == CREATED) body else bodyIfOk()

private val BUSY = setOf(429, 503)
private const val MAX_WAIT_SECONDS = 3600L

/** The server has too much to do. The answer says nothing about what was asked for. */
internal val HttpResponse.isBusy: Boolean
    get() = status in BUSY

/** How long the server asks to wait. */
internal val HttpResponse.retryAfterSeconds: Long?
    get() = header("Retry-After")?.toLongOrNull()?.coerceIn(1, MAX_WAIT_SECONDS)

/** Stills and recordings, with the same rules as the other requests of the app. */
class CamerasApi(private val session: Session, private val answers: Answers) {
    /** A still, or why there is none and how long to wait before the next request. */
    internal class StillAnswer(val still: Still, val wait: Duration?)

    internal suspend fun still(camera: String): StillAnswer {
        val path = pathOf("/api/cameras", camera, "/snapshot")
        return answers.read(::stillAnswer) {
            session.answer(ApiCall(Method.GET, path, type = JPEG, maxResponseBytes = MAX_PICTURE_BYTES))
        }
    }

    /** What was recorded [from] one time [to] another. */
    internal suspend fun timeline(camera: String, from: Instant, to: Instant): RecordedDay {
        val path = pathOf("/api/cameras", camera, "/timeline")
        val query = mapOf("from_us" to "${from.micros}", "to_us" to "${to.micros}")
        return answers.read({ RecordedDay.decode(it, from, to) }) { session.get(path, query) }
    }

    /**
     * The small picture of a recorded block, or null when it has none.
     *
     * @throws ApiException.ServerUnavailable when a busy server did not say whether there is one.
     */
    internal suspend fun thumbnail(camera: String, block: String): ByteArray? {
        val path = pathOf(pathOf("/api/cameras", camera, "/timeline/thumbnails/block").value, block)
        val call = ApiCall(Method.GET, path, type = JPEG, maxResponseBytes = MAX_PICTURE_BYTES)
        return answers.read(::thumbnailOf) { session.answer(call) }
    }

    /** Asks for the video of [window]. */
    internal suspend fun playback(camera: String, window: RecordingWindow): Playlist {
        val path = pathOf("/api/mobile/v1/cameras", camera, "/playback")
        val body =
            buildJsonObject {
                put("from_us", window.from.micros)
                put("to_us", window.to.micros)
                put("stream_profile_id", window.profile)
            }
        return answers.read({ Playlist.decode(it.bodyIfDone()) }) {
            session.answer(ApiCall(Method.POST, path, body = body))
        }
    }

    private fun thumbnailOf(response: HttpResponse): ByteArray? {
        if (response.isBusy) throw ApiException.ServerUnavailable(response.retryAfterSeconds)
        return response.body.takeIf { response.status == OK }
    }

    private fun stillAnswer(response: HttpResponse): StillAnswer {
        val capturedAt = response.header("X-Camera-Captured-At")?.let(::instantOrNull)
        // Nobody should take an old picture for a new one.
        val isPicture = response.status == OK && response.body.isNotEmpty() && capturedAt != null
        val still = when {
            isPicture -> Still.Picture(response.body, checkNotNull(capturedAt))
            response.isBusy -> Still.Missing(StillText.BUSY)
            else -> Still.Missing(StillText.of(parseObject(response.body)?.string("reason")))
        }
        return StillAnswer(still, response.retryAfterSeconds?.let(Duration::ofSeconds))
    }

    private companion object {
        const val OK = 200
        const val JPEG = "image/jpeg"
        const val MAX_PICTURE_BYTES = 4 * 1024 * 1024
    }
}
