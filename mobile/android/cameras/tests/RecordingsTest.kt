package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.INSTALLATION
import com.serviceradar.mobile.core.VirtualClock
import com.serviceradar.mobile.core.long
import com.serviceradar.mobile.core.string
import com.serviceradar.mobile.dashboards.Answers
import com.serviceradar.mobile.dashboards.json
import com.serviceradar.mobile.dashboards.ok
import com.serviceradar.mobile.dashboards.signedInSession
import java.time.Duration
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneOffset
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the shared scenarios do not reach. The camera recorded from 09:00 to 09:25 and from 10:00 to 10:05. */
@OptIn(ExperimentalCoroutinesApi::class)
class RecordingsTest {
    private val date = LocalDate.parse("2026-06-12")

    private fun at(time: String): Instant = date.atTime(LocalTime.parse(time)).toInstant(ZoneOffset.UTC)

    private inner class Life(private val test: TestScope) {
        /** The windows the app asked for, with their profile. */
        val windows = mutableListOf<String>()
        val thumbnails = mutableListOf<String>()
        var thumbnail = { ok(byteArrayOf(1)) }
        var instead: () -> HttpResponse? = { null }
        var delayMillis = 0L
        private val clock = VirtualClock(test.testScheduler)
        val media = FakeMedia(test.backgroundScope, clock)
        private val lengths = mutableMapOf<String, Duration>()
        private val session = test.signedInSession { answer(it) }
        val recordings = Recordings(
            "camera-1",
            CamerasApi(session, Answers(Dispatchers.Unconfined)),
            INSTALLATION,
            media,
            test.backgroundScope,
            clock,
            Recordings.Day(date, ZoneOffset.UTC),
        )
        val player get() = media.players.last()

        init {
            media.length = lengths::getValue
            recordings.recorded.show()
            look(1)
        }

        private suspend fun answer(request: HttpRequest): HttpResponse {
            val path = request.url.substringAfter(".com")
            return when {
                "/timeline?" in path -> ok(TIMELINE.joinToString(",", """{"data":{"blocks":[""", "]}}"))

                "/thumbnails/" in path -> {
                    thumbnails += path.substringAfterLast("/")
                    delay(1_000)
                    thumbnail()
                }

                else -> playback(request)
            }
        }

        private suspend fun playback(request: HttpRequest): HttpResponse {
            val (from, to) = listOf("from_us", "to_us").map { checkNotNull(request.json.long(it)) }
            windows += "${time(from)}-${time(to)} ${request.json.string("stream_profile_id")}"
            val number = windows.size
            delay(delayMillis)
            instead()?.let { return it }
            val path = "/api/mobile/v1/media/cameras/camera-1/playlist.m3u8?media_token=ticket-$number"
            lengths["https://host01.example.com$path"] = Duration.ofMillis((to - from) / 1_000)
            val answer = """{"data":{"playlist_path":"$path","from_us":$from,"to_us":$to}}"""
            return HttpResponse(201, emptyMap(), answer.toByteArray())
        }

        private fun time(micros: Long) = timeOf(micros).atOffset(ZoneOffset.UTC).toLocalTime().toString()

        /** The user looks at the player for some [seconds]. */
        fun look(seconds: Int) = repeat(seconds) {
            test.testScheduler.advanceTimeBy(1_000)
            test.testScheduler.runCurrent()
            recordings.update()
            test.testScheduler.runCurrent()
        }

        fun jump(time: String) {
            recordings.jumpTo(at(time))
            look(1)
        }

        fun assertShown(state: Playback.State, time: String, next: String? = null) =
            assertEquals(Playback(state, at(time), next?.let(::at)), recordings.playback.value)
    }

    private fun life(block: suspend Life.() -> Unit) = runTest { Life(this).block() }

    @Test
    fun aTimeInTheWindowNeedsNoRequest() = life {
        jump("09:00:00")
        jump("09:07:00")
        assertShown(Playback.State.PAUSED, "09:07:00")
        assertEquals(listOf("09:00-09:10 main"), windows)
        assertEquals(Duration.ofMinutes(7), player.position)
    }

    @Test
    fun aWindowEndsWhereTheProfileDoes() = life {
        recordings.play()
        look(20 * 60)
        assertEquals(listOf("09:00-09:10 main", "09:10-09:20 main", "09:20-09:25 small"), windows)
        assertEquals(1, media.players.size)
    }

    @Test
    fun aNextWindowThatComesLateIsPlayedAtTheEnd() = life {
        jump("09:00:00")
        recordings.play()
        delayMillis = 90_000
        look(9 * 60 + 30)
        assertEquals(2, windows.size)
        delayMillis = 0
        look(40)
        assertEquals(Playback.State.PLAYING, recordings.playback.value?.state)
        val at = checkNotNull(recordings.playback.value).at
        assertTrue("$at", at > at("09:10:00") && at < at("09:10:15"))
    }

    @Test
    fun aNextWindowThatFailsIsAskedForAgainAtTheEnd() = life {
        jump("09:00:00")
        recordings.play()
        instead = { HttpResponse(503, emptyMap(), byteArrayOf()) }
        look(9 * 60 + 30)
        assertEquals("only once while the video goes on", 2, windows.size)
        assertEquals(Playback.State.PLAYING, recordings.playback.value?.state)
        look(40)
        assertShown(Playback.State.FAILED, "09:10:00")
        instead = { null }
        recordings.retry()
        look(1)
        assertEquals(Playback.State.PLAYING, recordings.playback.value?.state)
    }

    @Test
    fun theLastPartOfTheDayEndsWithoutANextTime() = life {
        jump("10:04:50")
        recordings.play()
        look(20)
        assertShown(Playback.State.GAP, "10:05:00")
        recordings.step(isForward = true)
        look(1)
        assertShown(Playback.State.GAP, "10:05:00")
    }

    @Test
    fun stepsGoToTheStartOfAPart() = life {
        jump("10:01:00")
        recordings.step(isForward = false)
        look(1)
        assertShown(Playback.State.PAUSED, "09:00:00")
        jump("09:30:00")
        assertShown(Playback.State.GAP, "09:30:00", next = "10:00:00")
        recordings.play()
        look(1)
        assertEquals("10:00-10:05 main", windows.last())
        assertEquals(Playback.State.PLAYING, recordings.playback.value?.state)
    }

    @Test
    fun onlyTheLastJumpCounts() = life {
        delayMillis = 2_000
        recordings.jumpTo(at("09:01:00"))
        look(1)
        recordings.jumpTo(at("10:02:00"))
        look(5)
        assertShown(Playback.State.PAUSED, "10:02:00")
        assertEquals(1, player.opened.size)
    }

    @Test
    fun ticketsThatAreAlwaysRefusedEndTheTries() = life {
        jump("09:00:00")
        val before = windows.size
        media.refusesTickets = true
        player.fail(isRefused = true)
        look(5)
        assertEquals("the ticket is renewed once", 1, windows.size - before)
        assertShown(Playback.State.FAILED, "09:00:00")
    }

    @Test
    fun aUserWhoComesBackGoesOnAtTheSameTime() = life {
        jump("09:00:00")
        recordings.play()
        look(60)
        recordings.leave()
        assertTrue(player.isClosed)
        look(600)
        val at = checkNotNull(recordings.playback.value).at
        assertEquals(Playback(Playback.State.PAUSED, at), recordings.playback.value)
        recordings.play()
        look(10)
        assertEquals(at.plusSeconds(10), recordings.playback.value?.at)
    }

    @Test
    fun aFastFingerLoadsOnlyWhatItStopsAt() = life {
        for (time in listOf("09:01:00", "09:21:00", "10:01:00")) recordings.scrub(at(time))
        look(1)
        for (time in listOf("09:21:00", "10:01:00", "09:01:00")) recordings.scrub(at(time))
        look(3)
        assertEquals(listOf("block-3", "block-1"), thumbnails)
        assertTrue(recordings.thumbnail.value is Thumbnail.Picture)
        recordings.scrub(at("09:30:00"))
        assertEquals("nothing was recorded there", null, recordings.thumbnail.value)
    }

    @Test
    fun aBusyServerThatNamesNoTimeIsAskedAfterFiveSeconds() = life {
        thumbnail = { HttpResponse(429, emptyMap(), byteArrayOf()) }
        recordings.scrub(at("09:01:00"))
        look(5)
        assertEquals(Thumbnail.Busy, recordings.thumbnail.value)
        assertEquals(1, thumbnails.size)
        look(1)
        assertEquals(2, thumbnails.size)
    }

    @Test
    fun aBusyServerIsNotAskedForAPictureThatNobodyWants() = life {
        thumbnail = { HttpResponse(503, emptyMap(), byteArrayOf()) }
        recordings.scrub(at("09:01:00"))
        look(1)
        recordings.scrub(null)
        assertEquals(null, recordings.thumbnail.value)
        look(10)
        assertEquals(1, thumbnails.size)
        thumbnail = { ok(byteArrayOf(1)) }
        recordings.scrub(at("09:01:00"))
        assertEquals("the server may have time again", null, recordings.thumbnail.value)
        look(1)
        assertTrue(recordings.thumbnail.value is Thumbnail.Picture)
    }

    /** A finger goes first, and then one after the other of those that the user sees. */
    @Test
    fun thePicturesBesideTheDayAreAskedForOnceAndOnlyInSight() = life {
        recordings.seeBlocks(listOf("block-1", "block-2"))
        recordings.scrub(at("10:01:00"))
        look(3)
        assertEquals(listOf("block-3", "block-1", "block-2"), thumbnails)
        assertEquals(setOf("block-1", "block-2"), recordings.pictures.value.keys)
        recordings.seeBlocks(listOf("block-2", "block-3"))
        look(1)
        assertEquals("nothing is asked for twice", 3, thumbnails.size)
        assertEquals(setOf("block-2", "block-3"), recordings.pictures.value.keys)
    }

    @Test
    fun aSkipStaysOnTheDayAndNeedsATime() = life {
        recordings.skip(Duration.ofSeconds(10))
        assertEquals(null, recordings.playback.value)
        recordings.jumpTo(at("00:00:04"))
        recordings.skip(Duration.ofSeconds(-10))
        assertEquals(at("00:00:00"), recordings.playback.value?.at)
        recordings.jumpTo(at("23:59:56"))
        recordings.skip(Duration.ofSeconds(10))
        assertTrue(recordings.playback.value!!.at < at("23:59:59").plusSeconds(1))
    }

    private companion object {
        private fun block(number: Int, from: String, to: String, profile: String): String {
            val (start, end) = listOf(from, to).map { microsOf(Instant.parse("2026-06-12T${it}Z")) }
            return """{"id":"block-$number","timeline_start_us":$start,"timeline_end_us":$end,
                "stream_profile_id":"$profile","playable?":true}"""
        }

        val TIMELINE = listOf(
            block(1, "09:00:00", "09:20:00", "main"),
            block(2, "09:20:00", "09:25:00", "small"),
            block(3, "10:00:00", "10:05:00", "main"),
        )
    }
}
