package com.serviceradar.mobile.gallery

import com.serviceradar.mobile.ui.drawing.DayLanes
import com.serviceradar.mobile.ui.drawing.FailedGroup
import com.serviceradar.mobile.ui.drawing.FailedSite
import com.serviceradar.mobile.ui.drawing.FailureStep
import com.serviceradar.mobile.ui.drawing.Outage
import com.serviceradar.mobile.ui.drawing.Sample
import com.serviceradar.mobile.ui.drawing.ScoreLane
import com.serviceradar.mobile.ui.drawing.SiteOutages
import com.serviceradar.mobile.ui.drawing.TimeScore
import java.time.Duration
import java.time.Instant
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import kotlin.math.sin

/** Invented data: one night at an installation that does not exist. */
internal object Samples {
    private val clock = DateTimeFormatter.ofPattern("HH:mm").withZone(ZoneOffset.UTC)
    val now = at(26, 31)

    /** An hour over 23 is on the second day. */
    fun at(hour: Int, minute: Int): Instant =
        Instant.parse("2026-01-15T00:00:00Z") + Duration.ofMinutes(hour * 60L + minute)

    fun time(at: Instant): String = clock.format(at)

    val failure = listOf(
        FailedGroup("core-sw-01", listOf(FailureStep(at(26, 14), 1))),
        FailedGroup("ups-02", listOf(FailureStep(at(26, 14), 1))),
        FailedGroup("3 switches", listOf(FailureStep(at(26, 15), 3))),
        FailedGroup("5 access points", listOf(FailureStep(at(26, 15), 2), FailureStep(at(26, 16), 3))),
        FailedGroup("2 cameras", listOf(FailureStep(at(26, 16), 2))),
    )

    val largeFailure = listOf(
        FailedGroup("Core switches", listOf(FailureStep(at(26, 10), 2))),
        FailedGroup("Access switches", listOf(FailureStep(at(26, 11), 14), FailureStep(at(26, 13), 10))),
        FailedGroup(
            "Access points",
            listOf(FailureStep(at(26, 11), 60), FailureStep(at(26, 12), 90), FailureStep(at(26, 16), 34)),
        ),
        FailedGroup("Cameras", listOf(FailureStep(at(26, 12), 41))),
    )

    val sites = listOf(
        FailedSite("Harbor West", 62, 41, at(26, 9)),
        FailedSite("Mill Street", 88, 18, at(26, 17)),
        FailedSite("Old Town", 44, 12, at(26, 28)),
    )

    val day = DayLanes(
        listOf(
            SiteOutages("Harbor West", listOf(Outage(at(15, 40), at(16, 46), 12))),
            SiteOutages("Mill Street", listOf(Outage(at(12, 5), at(12, 7), 1), Outage(at(24, 52), at(25, 10), 4))),
            SiteOutages("Old Town", listOf(Outage(at(5, 0), at(6, 30), 2))),
        ),
        otherSites = 4,
        now,
    )

    val oneDay = DayLanes(listOf(SiteOutages("", listOf(Outage(at(20, 10), at(21, 0), 3)))), otherSites = 0, now)

    /** A line without chance, so that each picture is the same. */
    private fun wave(count: Int, from: Instant, seconds: Long, value: (Double) -> Double?) =
        List(count) { Sample(from.plusSeconds(it * seconds), value(it.toDouble())) }

    val disk = wave(97, at(20, 31), 225) { 71 + it * 0.177 + 0.3 * sin(it * 1.7) }
    val battery = wave(40, at(25, 52), 60) { if (it == 20.0) null else maxOf(4.0, 60 - it * 1.5) }
    val link = wave(40, at(25, 52), 60) { 70 + 6 * sin(it * 0.9) + if (it > 33) 16 else 0 }

    val score = TimeScore.of(
        listOf(
            ScoreLane(
                "Reply time",
                "none for 17 min",
                ScoreLane.Values.Replies(
                    wave(30, at(25, 45), 60) { 2 + 0.2 * sin(it * 2) + maxOf(0.0, it - 26) * 2.4 },
                    lastReply = at(26, 14),
                ),
                isFault = true,
                before = "2 ms",
            ),
            ScoreLane("Offline at Harbor West", "12 of 31", ScoreLane.Values.Failures(failure.flatMap { it.steps })),
            ScoreLane(
                "Uplink traffic",
                "96 Mbit/s",
                ScoreLane.Values.Amounts(wave(47, at(25, 45), 60) { if (it < 29) 400 + 25 * sin(it / 3) else 96.0 }),
                before = "410",
            ),
            ScoreLane("Errors in the logs", "57 since 02:14", ScoreLane.Values.Counts(errors(), Duration.ofMinutes(1))),
        ),
        at(25, 45),
        at(26, 14),
        now,
        TimeScore.Earlier(at(25, 52), "power lost"),
    )

    private fun errors() = List(46) { minute ->
        val count = if (minute < 29) (if (minute % 7 == 2) 1 else 0) else maxOf(1, 41 - minute)
        FailureStep(at(25, 45 + minute), count)
    }
}
