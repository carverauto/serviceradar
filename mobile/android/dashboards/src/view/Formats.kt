package com.serviceradar.mobile.dashboards.view

import java.time.DateTimeException
import java.time.Duration
import java.time.Instant
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.DateTimeFormatterBuilder
import java.time.format.FormatStyle
import java.util.Locale

/**
 * Writes times as people at the phone's place and in its language do. [is24Hour] is the setting of the phone, and
 * null leaves the clock to the language.
 */
class Formats(val zone: ZoneId, private val locale: Locale, is24Hour: Boolean? = null) {
    private val time = formatter(
        when (is24Hour) {
            null -> DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT)
            true -> DateTimeFormatter.ofPattern("HH:mm")
            false -> DateTimeFormatter.ofPattern("h:mm a")
        },
    )
    private val date = formatter(DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM))
    private val dateTime =
        if (is24Hour == null) {
            formatter(DateTimeFormatter.ofLocalizedDateTime(FormatStyle.MEDIUM, FormatStyle.SHORT))
        } else {
            DateTimeFormatterBuilder().append(date).appendLiteral(", ").append(time).toFormatter(locale).withZone(zone)
        }

    // The words of the app are English, and so is the order of its dates.
    private val day = formatter(DateTimeFormatter.ofPattern("d MMM"))
    private val weekday = formatter(DateTimeFormatter.ofPattern("EEEE"))
    private val second = formatter(DateTimeFormatter.ofPattern("HH:mm:ss"))

    fun time(at: Instant): String = time.format(at)

    /** With seconds, as log lines have it. */
    fun timeOfLine(at: Instant, now: Instant): String =
        if (isNear(at, now)) second.format(at) else "${day.format(at)}, ${second.format(at)}"

    /** Only the time when it is less than a day from [now], and only the day when it is longer ago. */
    fun point(at: Instant, now: Instant): String = if (isNear(at, now)) time(at) else day.format(at)

    /** The same with the day where it is needed, as in "Thursday 02:31" and "3 May, 12:20". */
    fun moment(at: Instant, now: Instant): String = when {
        at.atZone(zone).toLocalDate() == now.atZone(zone).toLocalDate() -> time(at)
        at > now && Duration.between(now, at) < Duration.ofDays(6) -> "${weekday.format(at)} ${time(at)}"
        else -> "${day.format(at)}, ${time(at)}"
    }

    private fun isNear(at: Instant, now: Instant) = Duration.between(at, now).abs() < Duration.ofDays(1)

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
