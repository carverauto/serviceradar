package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import io.kotest.property.Arb
import io.kotest.property.arbitrary.bind
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.arbitrary.of
import io.kotest.property.checkAll
import java.time.Duration
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class RecordedDayTest {
    private val start = Instant.parse("2026-06-12T00:00:00Z")
    private val end = start + Duration.ofDays(1)

    private data class Block(val from: Int, val to: Int, val profile: String = "main", val isPlayable: Boolean = true)

    private fun at(second: Int): Instant = start.plusSeconds(second.toLong())

    private fun day(vararg blocks: Block): RecordedDay {
        val entries = blocks.mapIndexed { index, block ->
            """{"id":"block-$index","timeline_start_us":${microsOf(at(block.from))},"playable?":${block.isPlayable},
                "timeline_end_us":${microsOf(at(block.to))},"stream_profile_id":"${block.profile}"}"""
        }
        return RecordedDay.decode("""{"data":{"blocks":$entries}}""".toByteArray(), start, end)
    }

    private fun RecordedDay.seconds() =
        parts.map { Duration.between(start, it.from).seconds.toInt() to Duration.between(start, it.to).seconds.toInt() }

    @Test
    fun onlyWhatCanBePlayedCountsAndASmallDifferenceIsNoGap() {
        val day = day(Block(100, 200), Block(201, 300), Block(303, 400, isPlayable = false), Block(400, 500))
        assertEquals(listOf(100 to 300, 400 to 500), day.seconds())
    }

    @Test
    fun aDayEndsAtMidnight() {
        assertEquals(listOf(0 to 60, 86_340 to 86_400), day(Block(-60, 60), Block(86_340, 86_500)).seconds())
    }

    /** One word for the whole gap, or none. */
    @Test
    fun aGapHasTheReasonOfAllOfItsTime() {
        fun reason(vararg gaps: Triple<Int, Int, String>): String? {
            val reported = gaps.map { (from, to, reason) ->
                """{"start_us":${microsOf(at(from))},"end_us":${microsOf(at(to))},"reason":"$reason"}"""
            }
            val blocks = listOf(0 to 100, 200 to 300).map { (from, to) ->
                """{"id":"b$from","timeline_start_us":${microsOf(at(from))},"playable?":true,
                    "timeline_end_us":${microsOf(at(to))},"stream_profile_id":"main"}"""
            }
            val body = """{"data":{"blocks":$blocks,"gaps":$reported}}"""
            return RecordedDay.decode(body.toByteArray(), start, end).gaps(end).single().reason
        }
        val stopped = "run_stopped"
        assertEquals("The recording stopped", reason(Triple(100, 200, stopped)))
        assertEquals("The recording stopped", reason(Triple(150, 200, stopped), Triple(100, 150, stopped)))
        assertEquals(null, reason(Triple(100, 150, stopped)))
        assertEquals(null, reason(Triple(100, 150, stopped), Triple(150, 200, "source_unavailable")))
        assertEquals("not a word for a user", null, reason(Triple(100, 200, "reason_of_next_year")))
    }

    /** Only the shared scenario of a day that is over has the server's gaps at its ends. */
    @Test
    fun aGapThatGoesOnEndsNowAndOnlyToday() {
        val block = """{"id":"b","timeline_start_us":${microsOf(at(0))},"playable?":true,
            "timeline_end_us":${microsOf(at(100))},"stream_profile_id":"main"}"""
        fun gaps(from: Int, now: Instant): List<RecordingGap> {
            val gap = """{"start_us":${microsOf(at(from))},"end_us":${microsOf(at(500))},"open?":true,
                "reason":"run_stopped"}"""
            val body = """{"data":{"blocks":[$block],"gaps":[$gap]}}"""
            return RecordedDay.decode(body.toByteArray(), start, end).gaps(now)
        }
        val word = "The recording stopped"
        assertEquals(listOf(RecordingGap(at(100), at(700), isOpen = true, word)), gaps(from = 0, now = at(700)))
        assertEquals(
            listOf(RecordingGap(at(100), end, isOpen = false, word)),
            gaps(from = 0, now = end.plusSeconds(60)),
        )
        assertEquals("only where the server has one", at(150), gaps(from = 150, now = at(700)).single().from)
    }

    /** The clocks go back at 02:00, so 01:30 is there twice. */
    @Test
    fun aTimeThatIsThereTwiceIsTheNearerOne() {
        val day = Recordings.Day(LocalDate.parse("2026-11-01"), ZoneId.of("America/Chicago"))
        val (first, second) = Instant.parse("2026-11-01T06:30:00Z") to Instant.parse("2026-11-01T07:30:00Z")
        assertEquals(first, day.at(1, 30, near = day.start))
        assertEquals(second, day.at(1, 30, near = day.end))
    }

    @Test
    fun aDayWithAClockChangeHasAllItsHours() {
        val day = Recordings.Day(LocalDate.parse("2026-11-01"), ZoneId.of("America/Chicago"))
        assertEquals(Duration.ofHours(25), Duration.between(day.start, day.end))
    }

    @Test
    fun anAnswerWithoutBlocksIsRefused() {
        for (body in listOf("[]", """{"data":{}}""", """{"data":{"blocks":null}}""")) {
            assertThrows(ApiException.Unexpected::class.java) { RecordedDay.decode(body.toByteArray(), start, end) }
        }
    }

    /** Several profiles can record at once, and one can end before the other. */
    @Test
    fun aWindowIsRecordedFromStartToEndInOneProfile() {
        val block = Arb.bind(Arb.int(0..3_000), Arb.int(1..1_500), Arb.of("main", "small")) { from, length, profile ->
            Block(from, from + length, profile)
        }
        runBlocking {
            checkAll(2_000, Arb.list(block, 0..8), Arb.int(0..5_000)) { blocks, second ->
                val window = day(*blocks.toTypedArray()).window(at(second))
                val isRecorded = blocks.any { second >= it.from && second < it.to }
                if (window == null) {
                    // A difference that is no gap counts as recorded.
                    check(!isRecorded) { "$blocks at $second" }
                } else {
                    val length = Duration.between(window.from, window.to)
                    check(window.from == at(second) && length <= Duration.ofMinutes(10) && !length.isZero) { "$window" }
                    for (each in second..<second + length.seconds.toInt()) {
                        val has = blocks.any { it.profile == window.profile && each >= it.from - 1 && each < it.to + 1 }
                        check(has) { "$blocks: $window has nothing at $each" }
                    }
                }
            }
        }
    }
}
