package com.serviceradar.mobile.ui.drawing

import java.time.Duration

/** "17 min", "1 h 6 min" or "2 days 3 h". Seconds are left out, because the checks run once a minute at most. */
fun durationText(length: Duration): String {
    val minutes = maxOf(0, length.toMinutes())
    val hours = minutes / 60
    val days = hours / 24
    return when {
        minutes == 0L -> "under 1 min"
        hours == 0L -> "$minutes min"
        days == 0L -> joined("$hours h", minutes % 60, "min")
        else -> joined(if (days == 1L) "1 day" else "$days days", hours % 24, "h")
    }
}

private fun joined(large: String, small: Long, unit: String) = if (small == 0L) large else "$large $small $unit"

/** "1 device" or "12 devices". */
internal fun devicesText(count: Int): String = if (count == 1) "1 device" else "$count devices"

/** "a", "a and b" or "a, b and c". */
internal fun listText(items: List<String>): String =
    if (items.size < 2) items.firstOrNull().orEmpty() else items.dropLast(1).joinToString() + " and " + items.last()

/** Leaves out the middle of a long name: the site stands at its front and the number at its end. */
fun shortened(name: String, length: Int): String {
    if (name.length <= length || length <= 2) return name
    val front = ((length - 1) * 9 + 19) / 20
    return name.take(front) + "…" + name.takeLast(length - 1 - front)
}
