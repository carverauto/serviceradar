package com.serviceradar.mobile.ui

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextMeasurer
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.drawing.shortened

/** Text that has been measured, with its size in dp. */
internal class Label(val layout: TextLayoutResult, val width: Float, val height: Float)

/** Draws in dp. */
internal class Pen(private val scope: DrawScope, private val measurer: TextMeasurer) {
    private val dp = scope.density
    val width = scope.size.width / dp
    val height = scope.size.height / dp

    fun bar(x: Float, y: Float, width: Float, height: Float, color: Color, radius: Float = 0f) {
        if (width <= 0 || height <= 0) return
        val corner = CornerRadius(minOf(radius, width / 2, height / 2) * dp)
        scope.drawRoundRect(color, Offset(x * dp, y * dp), Size(width * dp, height * dp), corner)
    }

    fun line(x1: Float, y1: Float, x2: Float, y2: Float, color: Color, width: Float = 1.5f, dash: List<Float>? = null) {
        val effect = dash?.let { PathEffect.dashPathEffect(it.map { part -> part * dp }.toFloatArray()) }
        scope.drawLine(color, Offset(x1, y1) * dp, Offset(x2, y2) * dp, width * dp, pathEffect = effect)
    }

    fun curve(points: List<Offset>, color: Color, width: Float, join: StrokeJoin = StrokeJoin.Round) =
        scope.drawPath(path(points), color, style = Stroke(width * dp, cap = StrokeCap.Butt, join = join))

    fun area(points: List<Offset>, color: Color) = scope.drawPath(path(points).apply { close() }, color)

    fun dot(center: Offset, radius: Float, color: Color) = scope.drawCircle(color, radius * dp, center * dp)

    fun hatch(x: Float, y: Float, width: Float, height: Float, color: Color) =
        scope.hatch(Offset(x, y) * dp, Size(width * dp, height * dp), color)

    fun label(text: String, color: Color, style: TextStyle = TypeScale.caption, weight: FontWeight? = null): Label {
        val full = style.copy(color = color, fontWeight = weight ?: style.fontWeight, fontFeatureSettings = "tnum")
        val layout = measurer.measure(text, full, maxLines = 1, softWrap = false)
        return Label(layout, layout.size.width / dp, layout.size.height / dp)
    }

    /** Leaves out the middle of a name that does not fit. */
    fun fitted(name: String, width: Float, color: Color, style: TextStyle, weight: FontWeight): Label =
        generateSequence(name.length) { it - 1 }.takeWhile { it >= minOf(4, name.length) }
            .map { label(shortened(name, it), color, style, weight) }
            .run { firstOrNull { it.width <= width } ?: last() }

    /** [alignX] and [alignY] say which part of the text is at the point: 0 is its start or top, 1 its end or bottom. */
    fun text(label: Label, x: Float, y: Float, alignX: Float = 0f, alignY: Float = 0.5f) =
        scope.drawText(label.layout, topLeft = Offset(x - alignX * label.width, y - alignY * label.height) * dp)

    private fun path(points: List<Offset>) = Path().apply {
        points.forEachIndexed { index, (x, y) -> if (index == 0) moveTo(x * dp, y * dp) else lineTo(x * dp, y * dp) }
    }
}

/**
 * A drawing is one thing for TalkBack, and in the largest text sizes it is only its [sentence]. Time runs from left to
 * right in every language.
 */
@Composable
internal fun Drawing(sentence: String, height: Dp, modifier: Modifier = Modifier, draw: Pen.() -> Unit) {
    if (isLargeText()) {
        Text(sentence, modifier.fillMaxWidth().padding(horizontal = LocalPageSide.current), style = TypeScale.body)
        return
    }
    Sketch(
        modifier.fillMaxWidth().height(height).clearAndSetSemantics {
            contentDescription = sentence
            role = Role.Image
        },
        draw,
    )
}

/** A drawing beside words that say the same. */
@Composable
internal fun Sketch(modifier: Modifier, draw: Pen.() -> Unit) {
    val measurer = rememberTextMeasurer()
    CompositionLocalProvider(LocalLayoutDirection provides LayoutDirection.Ltr) {
        Canvas(modifier) { Pen(this, measurer).draw() }
    }
}
