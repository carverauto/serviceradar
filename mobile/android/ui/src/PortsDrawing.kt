package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Palette
import com.serviceradar.mobile.design.Status

/** A port in a drawing. [load] is a part of its speed, when it is known. [number] is the one on the device. */
data class PortBox(val kind: Kind, val load: Float? = null, val number: String? = null) {
    enum class Kind { UP, DOWN, ERRORS, UNUSED, UNKNOWN }
}

private const val GAP = 3.5f

/** The height of a line with numbers. */
private const val WORDS = 17f
private const val FEW_COLUMNS = 12
private const val MANY_COLUMNS = 24
private const val WIDE = 620f

/**
 * The front of a device: two rows of ports, with the first one above the second, and the numbers of those at the ends. A
 * dark part is the load, a cross is a port that is down, an amber frame has errors, and an empty box is not in use. The
 * words beside it say the same.
 */
@Composable
fun PortsDrawing(ports: List<PortBox>, modifier: Modifier = Modifier) = BoxWithConstraints(modifier) {
    val tone = LocalTone.current
    val palette = LocalPalette.current
    val width = maxWidth.value
    val columns = if (width > WIDE) MANY_COLUMNS else FEW_COLUMNS
    val step = minOf(width / columns, 44f)
    val blocks = ports.chunked(2 * columns)
    val words = WORDS * LocalDensity.current.fontScale
    val heights = blocks.map { if (it.size > 1) 2 * (step + words) else step + words }
    Sketch(Modifier.fillMaxWidth().height((heights.sum() - GAP).dp)) {
        blocks.forEachIndexed { block, those ->
            val top = heights.take(block).sum() + words
            those.forEachIndexed { index, port ->
                port(port, Offset(index / 2 * step, top + index % 2 * step), step - GAP, tone, palette)
            }
            // The first and the last ones of both rows are enough to count from.
            for (index in setOf(0, 1, those.lastIndex - 1, those.lastIndex).filter { it in those.indices }) {
                val number = label(those[index].number ?: continue, tone.muted)
                val y = if (index % 2 == 0) top - words / 2 - 1 else top + 2 * step - GAP + words / 2
                text(number, index / 2 * step + (step - GAP) / 2, y, alignX = 0.5f)
            }
        }
    }
}

private fun Pen.port(port: PortBox, at: Offset, size: Float, tone: Tone, palette: Palette) {
    val (x, y) = at
    val radius = minOf(4f, size / 5)
    when (port.kind) {
        PortBox.Kind.DOWN -> {
            bar(x, y, size, size, tone.critical, radius)
            val (low, high) = size * 0.3f to size * 0.7f
            line(x + low, y + low, x + high, y + high, palette.field.ink, 2f)
            line(x + low, y + high, x + high, y + low, palette.field.ink, 2f)
        }

        PortBox.Kind.UNUSED -> frame(x, y, size, radius, tone.outline, palette.canvas, 1.3f)

        PortBox.Kind.UNKNOWN -> {
            frame(x, y, size, radius, tone.outline, palette.canvas, 1.3f)
            hatch(x + 2, y + 2, size - 4, size - 4, tone.outline)
        }

        PortBox.Kind.UP -> {
            bar(x, y, size, size, palette.subtle, radius)
            load(port, x, y, size, tone)
        }

        PortBox.Kind.ERRORS -> {
            frame(x, y, size, radius, tone.warning, palette.subtle, 2.5f)
            load(port, x, y, size, tone)
            val sign = label("!", palette.status(Status.WARNING).foreground, weight = FontWeight.Bold)
            if (sign.height < size * 0.8f) text(sign, x + size / 2, y + size * 0.36f, alignX = 0.5f)
        }
    }
}

private fun Pen.frame(x: Float, y: Float, size: Float, radius: Float, color: Color, ground: Color, line: Float) {
    bar(x, y, size, size, color, radius)
    bar(x + line, y + line, size - 2 * line, size - 2 * line, ground, radius - line / 2)
}

/** A port that carries anything at all has a thin line. */
private fun Pen.load(port: PortBox, x: Float, y: Float, size: Float, tone: Tone) {
    val load = port.load ?: return
    val inner = size - 6
    val height = maxOf(1.5f, inner * load.coerceIn(0f, 1f))
    if (load > 0) bar(x + 3, y + size - 3 - height, inner, height, tone.ink, 1f)
}
