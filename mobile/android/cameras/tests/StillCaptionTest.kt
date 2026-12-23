package com.serviceradar.mobile.cameras

import java.time.Instant
import java.time.ZoneId
import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Test

/** The place of the user is two hours ahead of UTC. */
class StillCaptionTest {
    private fun caption(captured: String, now: String): String = Still.Picture(byteArrayOf(), Instant.parse(captured))
        .caption(Instant.parse(now), ZoneId.of("Europe/Berlin"), Locale.GERMANY)

    @Test
    fun aPictureOfTodayHasOnlyItsTime() {
        assertEquals("Picture from 11:10", caption("2026-06-12T09:10:00Z", now = "2026-06-12T09:11:00Z"))
        // On the same day only for the user.
        assertEquals("Picture from 00:10", caption("2026-06-12T22:10:00Z", now = "2026-06-13T10:00:00Z"))
        assertEquals("Picture from 00:00", caption("2026-06-12T22:00:00Z", now = "2026-06-12T22:00:00Z"))
    }

    @Test
    fun anOlderPictureHasItsDateToo() {
        assertEquals("Picture from 11.06.2026, 11:10", caption("2026-06-11T09:10:00Z", now = "2026-06-12T09:11:00Z"))
        // On the same day only in UTC.
        assertEquals("Picture from 12.06.2026, 23:50", caption("2026-06-12T21:50:00Z", now = "2026-06-12T22:05:00Z"))
        assertEquals("Picture from 12.06.2026, 23:59", caption("2026-06-12T21:59:59Z", now = "2026-06-12T22:00:00Z"))
    }
}
