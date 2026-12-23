package com.serviceradar.mobile.ui

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.DarkPalette

/** The colours of the icon. They belong to the mark and are no tokens. */
private class MarkColors(val tile: Color?, val outer: Color, val inner: Color, val wedge: Color)

private val Light = MarkColors(Color(0xFF0B7A48), Color(0xFF0A653B), Color(0xFF064C2C), Color.White)
private val Dark = MarkColors(Color(0xFF0B1A1C), Color(0xFF15332C), Color(0xFF245A47), Color(0xFF5AD69B))
private val OnField = MarkColors(null, Color.Black.copy(alpha = 0.22f), Color.Black.copy(alpha = 0.32f), Color.White)

/**
 * The mark of ServiceRadar, in the same forms as the app icon. [isOnField] leaves out the square, for a red or green
 * field. [turn] is how many degrees the wedge has turned from its place.
 */
@Composable
fun BrandMark(modifier: Modifier = Modifier, isOnField: Boolean = false, size: Dp = 32.dp, turn: Float = 0f) {
    val colors = when {
        isOnField -> OnField
        LocalPalette.current === DarkPalette -> Dark
        else -> Light
    }
    Canvas(modifier.size(size)) {
        colors.tile?.let { drawRoundRect(it, cornerRadius = CornerRadius(this.size.width * 0.225f)) }
        // The icon is drawn on 1024 units. A field shows only its largest circle.
        val unit = this.size.width / if (isOnField) 840 else 1024
        drawCircle(colors.outer, 420 * unit)
        drawCircle(colors.inner, 237.3f * unit)
        drawArc(
            colors.wedge,
            startAngle = -68f + turn,
            sweepAngle = 46f,
            useCenter = true,
            topLeft = center - Offset(420 * unit, 420 * unit),
            size = Size(840 * unit, 840 * unit),
        )
        drawCircle(Color.White, 70.6f * unit)
    }
}
