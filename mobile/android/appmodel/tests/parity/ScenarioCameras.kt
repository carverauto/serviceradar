package com.serviceradar.mobile.appmodel.parity

import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.screens.CameraListScreen
import com.serviceradar.mobile.appmodel.screens.CameraScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.cameras.CameraListView
import com.serviceradar.mobile.cameras.CameraQuery
import com.serviceradar.mobile.cameras.FakeMedia
import com.serviceradar.mobile.cameras.LiveEvent
import com.serviceradar.mobile.cameras.LiveState
import com.serviceradar.mobile.cameras.Playback
import com.serviceradar.mobile.cameras.RecordingText
import com.serviceradar.mobile.cameras.Recordings
import com.serviceradar.mobile.cameras.Still
import com.serviceradar.mobile.cameras.TRY_AGAIN
import com.serviceradar.mobile.cameras.Thumbnail
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.CameraState
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.RowsView
import com.serviceradar.mobile.explore.Stale
import java.time.Clock
import java.time.Duration
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long

/** The cameras of the signed-in user, in the words of the scenarios. */
class ScenarioCameras(
    private val formats: Formats,
    private val media: FakeMedia,
    private val clock: Clock,
    private val ready: () -> AppState.Ready,
) {
    /** The cameras whose tiles were scrolled into sight, and the rows that the list had then. */
    private var tiles = emptyList<String>()
    private var rowsThen = emptyList<String?>()

    /** Returns false for a word that is about something else. */
    fun perform(screen: Screen, action: String, parameters: JsonObject): Boolean {
        when (screen) {
            is CameraListScreen -> return performInList(screen, action, parameters)
            is CameraScreen -> return performOnCamera(screen, action, parameters)
            else -> return false
        }
    }

    private fun performInList(screen: CameraListScreen, action: String, parameters: JsonObject): Boolean {
        when (action) {
            "search" -> screen.search(parameters.getValue("text").text)

            "choose" -> {
                val groups = listOf(CameraQuery.AVAILABILITY, CameraQuery.vendors(screen.vendors.value))
                val group = groups.single { it.title == parameters.getValue("group").text }
                val choice = parameters.getValue("choice").text
                check(group.choices.any { it.title == choice }) { "no choice $choice" }
                screen.choose(group, choice)
            }

            "pull" -> screen.refresh()

            "press" -> {
                check(parameters.getValue("button").text == view(screen).moreNotOnline) { "no such button" }
                screen.showNotOnline()
            }

            "load_more" -> screen.rows.loadMore()

            "see_tiles" -> {
                val rows = rows(screen).rows
                rowsThen = rows.map { it.key }
                tiles = parameters.getValue("indexes").jsonArray.map { checkNotNull(rows[it.jsonPrimitive.int].key) }
                screen.see(tiles)
            }

            else -> return false
        }
        return true
    }

    fun camera(screen: CameraListScreen, index: Int): Camera =
        checkNotNull(Camera.of(rows(screen).rows[index].source)) { "row $index names no camera" }

    private fun performOnCamera(screen: CameraScreen, action: String, parameters: JsonObject): Boolean {
        fun parameter(name: String) = parameters.getValue(name).jsonPrimitive
        val recordings by lazy { checkNotNull(screen.recordings) { "no recordings" } }
        when (action) {
            "retry" -> if (screen.live?.state?.value?.canRetry == true) screen.live?.retry() else recordings.retry()

            "first_frame" -> media.viewers.last().report(LiveEvent.FirstFrame)

            "connection_fails" -> media.viewers.last().report(LiveEvent.Failed)

            "network_change" -> media.changeNetwork(parameter("metered").boolean)

            "open_recordings" -> {
                val (date, zone) = parameter("day").text to parameter("zone").text
                recordings.open(Recordings.Day(LocalDate.parse(date), ZoneId.of(zone)))
                screen.show(CameraScreen.Part.RECORDINGS)
            }

            "jump_to" -> recordings.jumpTo(timeOf(parameter("time").text, recordings.day.value))

            "scrub" -> recordings.scrub(parameter("time").contentOrNull?.let { timeOf(it, recordings.day.value) })

            "step" -> recordings.step(isForward = parameter("to").text == "next")

            "skip" -> recordings.skip(Duration.ofSeconds(parameter("seconds").long))

            "play" -> recordings.play()

            "pause" -> recordings.pause()

            "player_fails" -> media.players.last().fail(isRefused = parameter("status").int == FORBIDDEN)

            else -> return false
        }
        return true
    }

    private fun timeOf(text: String, day: Recordings.Day): Instant =
        day.date.atTime(LocalTime.parse(text)).atZone(day.zone).toInstant()

    fun view(screen: CameraListScreen): CameraListView =
        screen.view(screen.rows.state.value, screen.start.value, screen.isAsking.value, name()) { it.message(name()) }

    private fun rows(screen: CameraListScreen): RowsView = view(screen).rows

    private fun name() = ready().installation.displayName

    /** What the [screen] shows for one key of an `expect` step, or null for a key that is about something else. */
    fun value(screen: Screen, key: String): JsonElement? = when (screen) {
        is CameraListScreen -> valueOfList(screen, key)
        is CameraScreen -> valueOfCamera(screen, key)
        else -> null
    }

    private fun valueOfList(screen: CameraListScreen, key: String): JsonElement? = when (key) {
        "rows_failure" -> JsonPrimitive(
            Stale.of(screen.stale.value, screen.rows.state.value)?.text({
                it.message(name())
            }, formats, clock.instant()),
        )

        "query" -> JsonPrimitive(screen.state.value.query.text)

        // Only the chips and the search field make this query.
        "custom" -> JsonPrimitive(false)

        "rows" -> texts(rows(screen).rows.map { it.row.title })

        "sentence" -> JsonPrimitive(view(screen).sentence)

        "states" -> texts(rows(screen).rows.map { CameraState.text(it.source, clock.instant()) })

        "more_not_online" -> JsonPrimitive(view(screen).moreNotOnline)

        "more" -> JsonPrimitive(rows(screen).hasMore)

        "message" -> JsonPrimitive(rows(screen).let { (it.failure ?: it.empty).takeIf { _ -> it.rows.isEmpty() } })

        "stills" -> {
            val rows = rows(screen).rows
            val inSight = if (rows.map { it.key } == rowsThen) rows.filter { it.key in tiles } else emptyList()
            stills(inSight.associate { it.row.title to screen.stills.value[it.key] })
        }

        else -> null
    }

    private fun valueOfCamera(screen: CameraScreen, key: String): JsonElement? {
        val live = screen.live?.state?.value
        val playback = screen.recordings?.playback?.value
        return when (key) {
            "title" -> JsonPrimitive(screen.title)

            "parts" -> texts(screen.parts.map { it.title })

            "live" -> JsonPrimitive(live?.word)

            "message" -> {
                val recorded = screen.recordings?.let(::message)
                JsonPrimitive(if (live == LiveState.Off) recorded ?: live.text else live?.text ?: recorded)
            }

            "actions" -> texts(
                listOf(TRY_AGAIN).filter { live?.canRetry == true || playback?.state == Playback.State.FAILED },
            )

            "stills" -> {
                val still = screen.stills.value[screen.camera.id].takeIf { live != LiveState.Live }?.above(live?.text)
                stills(mapOf(screen.title to still))
            }

            "recorded" -> recorded(checkNotNull(screen.recordings))

            "gaps" -> gaps(checkNotNull(screen.recordings))

            "player" -> {
                screen.recordings?.update()
                screen.recordings?.playback?.value?.let { player(it, screen.recordings!!.day.value.zone) } ?: JsonNull
            }

            "thumbnail" -> when (screen.recordings?.thumbnail?.value) {
                is Thumbnail.Picture -> JsonPrimitive("picture")
                Thumbnail.Busy -> JsonPrimitive(RecordingText.THUMBNAIL_BUSY)
                null -> JsonNull
            }

            else -> null
        }
    }

    private fun message(recordings: Recordings): String? = when (val recorded = recordings.recorded.state.value) {
        PartState.Loading -> null

        PartState.Empty -> RecordingText.NOTHING_RECORDED

        is PartState.Failed -> recorded.error.message(name())

        is PartState.Shown ->
            RecordingText.NOT_PLAYED.takeIf { recordings.playback.value?.state == Playback.State.FAILED }
    }

    private fun recorded(recordings: Recordings): JsonElement {
        val zone = recordings.day.value.zone
        val parts = (recordings.recorded.state.value as? PartState.Shown)?.value?.parts.orEmpty()
        return JsonArray(
            parts.map { JsonObject(mapOf("from" to time(it.from, zone), "to" to time(it.to, zone))) },
        )
    }

    private fun gaps(recordings: Recordings): JsonElement {
        val zone = recordings.day.value.zone
        val gaps = (recordings.recorded.state.value as? PartState.Shown)?.value?.gaps(clock.instant()).orEmpty()
        return JsonArray(
            gaps.map {
                JsonObject(
                    mapOf(
                        "from" to time(it.from, zone),
                        "to" to (if (it.isOpen) JsonNull else time(it.to, zone)),
                        "length" to JsonPrimitive(it.length),
                        "reason" to JsonPrimitive(it.reason),
                    ),
                )
            },
        )
    }

    private fun player(playback: Playback, zone: ZoneId) = JsonObject(
        mapOf(
            "state" to JsonPrimitive(playback.state.name.lowercase()),
            "at" to time(playback.at, zone),
            "next" to (playback.next?.let { time(it, zone) } ?: JsonNull),
        ),
    )

    /** With its seconds, also when they are zero. */
    private fun time(at: Instant, zone: ZoneId) =
        JsonPrimitive(at.atZone(zone).toLocalTime().let { "%02d:%02d:%02d".format(it.hour, it.minute, it.second) })

    /** Without those that wait for their first answer. */
    private fun stills(byTitle: Map<String, Still?>) = JsonObject(
        buildMap {
            for ((title, still) in byTitle) {
                when (still) {
                    is Still.Picture -> put(
                        title,
                        fields("captured_at" to "${still.capturedAt}", "age" to still.age(clock.instant())),
                    )

                    is Still.Missing -> put(title, fields("message" to still.message))

                    null -> Unit
                }
            }
        },
    )

    private fun fields(vararg pairs: Pair<String, String>) =
        JsonObject(pairs.toMap().mapValues { JsonPrimitive(it.value) })

    private fun texts(items: List<String>) = JsonArray(items.map(::JsonPrimitive))

    private companion object {
        const val FORBIDDEN = 403
    }
}
