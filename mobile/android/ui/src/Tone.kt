package com.serviceradar.mobile.ui

import androidx.compose.material3.LocalContentColor
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import com.serviceradar.mobile.design.LightPalette
import com.serviceradar.mobile.design.Palette
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status

/**
 * The colours on a ground. All drawings and buttons take them from here, so that each can stand on the canvas and on
 * a red or green field.
 *
 * [outline] is for thin lines of charts, [line] for hairlines between rows, [selected] for second buttons, [critical]
 * for blocks and marks of devices that do not answer, and [answer] for the button that answers an alert.
 */
@Immutable
class Tone(
    val ink: Color,
    val muted: Color,
    val outline: Color,
    val line: Color,
    val selected: Color,
    val critical: Color,
    val warning: Color,
    val criticalText: Color,
    val answer: Color,
    val onAnswer: Color,
    val main: Color,
    val onMain: Color,
    val link: Color,
)

val LocalTone = compositionLocalOf { canvasTone(LightPalette) }

/** The space at the sides of a page. Drawings run to its edge, words do not. */
val LocalPageSide = staticCompositionLocalOf { Spacing.side }

internal fun canvasTone(palette: Palette) = Tone(
    ink = palette.ink,
    muted = palette.muted,
    outline = palette.outline,
    line = palette.line,
    selected = palette.selected,
    critical = palette.status(Status.CRITICAL).fill,
    warning = palette.status(Status.WARNING).fill,
    criticalText = palette.status(Status.CRITICAL).foreground,
    answer = palette.ink,
    onAnswer = palette.canvas,
    main = palette.brandFill,
    onMain = palette.onBrand,
    link = palette.brand,
)

private fun fieldTone(palette: Palette, onButton: Color): Tone {
    val field = palette.field
    return Tone(
        ink = field.ink,
        muted = field.muted,
        outline = field.outline,
        line = field.line,
        selected = field.selected,
        critical = field.ink,
        warning = field.ink,
        criticalText = field.ink,
        answer = field.ink,
        onAnswer = onButton,
        main = field.ink,
        onMain = onButton,
        link = field.ink,
    )
}

internal fun criticalTone(palette: Palette) = fieldTone(palette, palette.field.onCriticalButton)

internal fun calmTone(palette: Palette) = fieldTone(palette, palette.field.onCalmButton)

@Composable
internal fun WithTone(tone: Tone, content: @Composable () -> Unit) =
    CompositionLocalProvider(LocalTone provides tone, LocalContentColor provides tone.ink, content = content)

/** Drawings are sentences then, and buttons stand below each other. */
@Composable
fun isLargeText(): Boolean = LocalDensity.current.fontScale > 1.5f
