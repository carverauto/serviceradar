package com.serviceradar.mobile.dashboards.view

import java.time.DateTimeException
import java.time.Duration
import java.time.Instant
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

/** Writes times as people at the phone's place and in its language do. */
class Formats(private val zone: ZoneId, private val locale: Locale) {
    private val time = formatter(DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT))
    private val date = formatter(DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM))
    private val dateTime = formatter(DateTimeFormatter.ofLocalizedDateTime(FormatStyle.MEDIUM, FormatStyle.SHORT))

    fun time(at: Instant): String = time.format(at)

    /** The ends of a time axis: times within a day, and dates over more than one. */
    internal fun ends(start: Instant, end: Instant): Pair<String, String> {
        val format = if (Duration.between(start, end) > Duration.ofDays(1)) date else time
        return format.format(start) to format.format(end)
    }

    fun dateTime(at: Instant): String = dateTime.format(at)

    /** Returns [text] as it is when it is not a time. */
    fun dateTime(text: String): String = try {
        dateTime.format(OffsetDateTime.parse(text))
    } catch (_: DateTimeException) {
        text
    }

    private fun formatter(style: DateTimeFormatter) = style.withLocale(locale).withZone(zone)
}
