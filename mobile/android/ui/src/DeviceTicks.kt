package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp

private const val MOST_TICKS = 40
private const val FEWEST_TICKS = 20

/** How many devices fill the width of [DeviceTicks], when those of these [totals] stand below each other. */
fun ticksAcross(totals: List<Int>): Int = maxOf(FEWEST_TICKS, totals.filter { it <= MOST_TICKS }.maxOrNull() ?: 0)

/**
 * The devices of a site: a block for each that is offline, an empty box for each that is unknown and a thin line for
 * the others. [across] of them fill the width. Many devices are one bar with their shares. The words beside it say the
 * same.
 */
@Composable
fun DeviceTicks(offline: Int, unknown: Int, online: Int, across: Int, modifier: Modifier = Modifier) {
    val tone = LocalTone.current
    val total = offline + unknown + online
    Sketch(modifier.fillMaxWidth().height(18.dp)) {
        if (total > MOST_TICKS) return@Sketch shares(offline, unknown, total, tone)
        val step = width / maxOf(across, total)
        for (index in 0 until total) {
            val x = index * step
            when {
                index < offline -> bar(x, 0f, step - 1.5f, height, tone.critical, 2f)
                index < offline + unknown -> box(x + 0.8f, 0.8f, step - 3f, height - 1.6f, tone.ink)
                else -> bar(x + (step - 1.7f) / 2, 5f, 1.7f, height - 10, tone.outline)
            }
        }
    }
}

private fun Pen.shares(offline: Int, unknown: Int, total: Int, tone: Tone) {
    // One device of thousands is seen, too.
    fun part(count: Int) = if (count == 0) 0f else maxOf(4f, width * count / total)
    val red = part(offline)
    val empty = part(unknown)
    bar(0f, 0f, red - 1.5f, height, tone.critical, 2f)
    if (empty > 0) box(red + 0.8f, 0.8f, empty - 3f, height - 1.6f, tone.ink)
    bar(red + empty, 6f, width - red - empty, height - 12, tone.outline, 2f)
}

private fun Pen.box(x: Float, y: Float, width: Float, height: Float, color: Color) {
    val (right, bottom) = x + maxOf(1f, width) to y + height
    val corners = listOf(Offset(x, y), Offset(right, y), Offset(right, bottom), Offset(x, bottom), Offset(x, y))
    curve(corners, color, 1.5f)
}
