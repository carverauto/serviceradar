package com.serviceradar.mobile.ui

import androidx.compose.animation.core.LinearOutSlowInEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status

/** The ground of the first part of a page. It says how the network is before a word is read. */
enum class FieldState {
    /** Critical, and nobody has it. */
    CRITICAL,

    /** Everything answers. */
    CALM,

    /** Critical, and somebody has it. */
    CRITICAL_EDGE,

    /** Something small, or only a warning. */
    WARNING_EDGE,

    /** The last known state, because there is no newer one. */
    OLD,
    PLAIN,
}

/**
 * The first part of a page, from the top of the screen: [content] begins with the space for the status bar. It keeps
 * the space at the sides itself, because drawings run to the edge.
 */
@Composable
fun StateField(state: FieldState, modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) {
    val palette = LocalPalette.current
    val tone = when (state) {
        FieldState.CRITICAL -> criticalTone(palette)
        FieldState.CALM -> calmTone(palette)
        else -> canvasTone(palette)
    }
    val ground = when (state) {
        FieldState.CALM -> palette.field.calm
        FieldState.OLD -> palette.surface
        else -> palette.canvas
    }
    val edge = when (state) {
        FieldState.CRITICAL_EDGE -> palette.status(Status.CRITICAL).fill
        FieldState.WARNING_EDGE -> palette.status(Status.WARNING).fill
        else -> null
    }
    // The red runs out upwards when somebody takes the alert.
    val red by animateFloatAsState(
        if (state == FieldState.CRITICAL) 1f else 0f,
        tween(420, easing = LinearOutSlowInEasing),
        label = "red field",
    )
    TapWhenTaken(state)
    WithTone(tone) {
        Column(
            modifier.fillMaxWidth().drawWithContent {
                drawRect(ground)
                drawRect(palette.field.critical, size = Size(size.width, size.height * red))
                drawContent()
                edge?.let {
                    val width = 6.dp.toPx()
                    val start = if (layoutDirection == LayoutDirection.Ltr) 0f else size.width - width
                    drawRect(it, Offset(start, 0f), Size(width, size.height))
                }
                if (state == FieldState.OLD) {
                    val height = 12.dp.toPx()
                    hatch(Offset(0f, size.height - height), Size(size.width, height), tone.outline)
                }
            }.padding(bottom = if (state == FieldState.OLD) 34.dp else Spacing.aboveSection),
            content = content,
        )
    }
}

@Composable
private fun TapWhenTaken(state: FieldState) {
    val haptic = LocalHapticFeedback.current
    var before by remember { mutableStateOf(state) }
    LaunchedEffect(state) {
        if (before == FieldState.CRITICAL && state == FieldState.CRITICAL_EDGE) {
            haptic.performHapticFeedback(HapticFeedbackType.Confirm)
        }
        before = state
    }
}

/** Diagonal lines: this is not known. */
internal fun DrawScope.hatch(topLeft: Offset, size: Size, color: Color) {
    val end = topLeft + Offset(size.width, size.height)
    clipRect(topLeft.x, topLeft.y, end.x, end.y) {
        val step = 7.dp.toPx()
        generateSequence(topLeft.x - size.height) { it + step }.takeWhile { it < end.x }.forEach { x ->
            drawLine(color, Offset(x, end.y), Offset(x + size.height, topLeft.y), 1.8.dp.toPx())
        }
    }
}
