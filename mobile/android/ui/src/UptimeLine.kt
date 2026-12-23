package com.serviceradar.mobile.ui

import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp

/** A time in which a device was in one state, as parts of the whole. An outage has its length in [label]. */
data class UptimePart(val kind: Kind, val start: Float, val end: Float, val label: String = "") {
    enum class Kind { ONLINE, OFFLINE, UNKNOWN }
}

private const val LINE = 4f
private const val BLOCK = 24f

/**
 * When a device was online: a line while it was, a red block while it was not, and hatched when nobody knows. The
 * longest outages have their length beside them. [sentence] says it in words.
 */
@Composable
fun UptimeLine(parts: List<UptimePart>, start: String, end: String, sentence: String, modifier: Modifier = Modifier) {
    val tone = LocalTone.current
    val side = LocalPageSide.current.value
    val text = 18 * LocalDensity.current.fontScale
    val block = if (parts.all { it.kind == UptimePart.Kind.ONLINE }) LINE else BLOCK
    Drawing(sentence, (block + text + 4).dp, modifier) {
        val length = width - 2 * side
        val x = { place: Float -> side + place * length }
        for (part in parts.sortedBy { it.kind == UptimePart.Kind.OFFLINE }) {
            val from = x(part.start)
            val size = x(part.end) - from
            when (part.kind) {
                UptimePart.Kind.ONLINE -> bar(from, 0f, size, LINE, tone.outline)

                // A short one can still be seen.
                UptimePart.Kind.UNKNOWN -> hatch(from, 0f, maxOf(3f, size), BLOCK, tone.outline)

                UptimePart.Kind.OFFLINE ->
                    bar(minOf(from, width - side - 3), 0f, maxOf(3f, size), BLOCK, tone.critical, 1f)
            }
        }
        labels(parts, x, tone)
        val y = block + 4 + text / 2
        text(label(start, tone.muted), side, y)
        text(label(end, tone.muted), width - side, y, alignX = 1f)
    }
}

/** Behind their block, the longest first, as long as there is room. */
private fun Pen.labels(parts: List<UptimePart>, x: (Float) -> Float, tone: Tone) {
    val taken = parts.filter { it.kind != UptimePart.Kind.ONLINE }
        .map { x(it.start) - 2..maxOf(x(it.end), x(it.start) + 3) + 2 }.toMutableList()
    for (part in parts.filter { it.label.isNotEmpty() }.sortedByDescending { it.end - it.start }) {
        val words = label(part.label, tone.ink, weight = FontWeight.SemiBold)
        val from = maxOf(x(part.end), x(part.start) + 3) + 5
        val place = from..from + words.width
        if (place.endInclusive > x(1f) ||
            taken.any { it.start < place.endInclusive && place.start < it.endInclusive }
        ) {
            continue
        }
        taken += place
        text(words, from, (BLOCK + LINE) / 2 + 1)
    }
}
