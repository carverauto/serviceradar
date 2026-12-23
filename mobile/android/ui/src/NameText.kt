package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.BoxWithConstraintsScope
import androidx.compose.material3.LocalTextStyle
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.IntrinsicMeasurable
import androidx.compose.ui.layout.IntrinsicMeasureScope
import androidx.compose.ui.layout.LayoutModifier
import androidx.compose.ui.layout.Measurable
import androidx.compose.ui.layout.MeasureResult
import androidx.compose.ui.layout.MeasureScope
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.text
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.ui.drawing.unbroken

/**
 * A text with names in it, such as "core-sw-01 is offline". A line never ends inside a name, and one that is longer
 * than a line loses its middle. TalkBack reads all of it.
 */
@Composable
fun NameText(
    text: String,
    modifier: Modifier = Modifier,
    style: TextStyle = LocalTextStyle.current,
    color: Color = Color.Unspecified,
    maxLines: Int = Int.MAX_VALUE,
) {
    val whole = modifier.clearAndSetSemantics { this.text = AnnotatedString(text) }
    val shown = @Composable { words: String, inner: Modifier ->
        Text(words, inner, color, overflow = TextOverflow.Ellipsis, maxLines = maxLines, style = style)
    }
    val longest = remember(text) { text.split(' ').maxBy { it.length } }
    val density = LocalDensity.current
    val width = with(density) { style.fontSize.toDp() } * longest.length * LETTER
    // Hardly any name needs to be measured.
    if (width < NARROW) return shown(remember(text) { unbroken(text) { true } }, whole)
    val measurer = rememberTextMeasurer()
    val words = { room: Int ->
        unbroken(text) { measurer.measure(it, style, softWrap = false, maxLines = 1).size.width <= room }
    }
    val height = remember(text, style, maxLines, measurer) {
        HeightByWidth { room ->
            val width = Constraints(maxWidth = room)
            measurer.measure(
                words(room),
                style,
                TextOverflow.Ellipsis,
                maxLines = maxLines,
                constraints = width,
            ).size.height
        }
    }
    BoxWithConstraints(whole.then(height)) {
        val room = constraints.maxWidth
        shown(remember(text, room, style, density) { words(room) }, Modifier)
    }
}

/** Answers for a box that knows its height only when it is drawn. The grid of a dashboard asks before. */
private class HeightByWidth(private val height: (width: Int) -> Int) : LayoutModifier {
    override fun MeasureScope.measure(measurable: Measurable, constraints: Constraints): MeasureResult {
        val placed = measurable.measure(constraints)
        return layout(placed.width, placed.height) { placed.place(0, 0) }
    }

    override fun IntrinsicMeasureScope.minIntrinsicHeight(measurable: IntrinsicMeasurable, width: Int) = height(width)

    override fun IntrinsicMeasureScope.maxIntrinsicHeight(measurable: IntrinsicMeasurable, width: Int) = height(width)
}

/** The width of a letter as a part of its height, more than most have. */
private const val LETTER = 0.62f

/** Less than any place for a name has. */
private val NARROW = 150.dp

/**
 * All of a value, such as a host name or an ID. One that is a little longer than the line gets smaller, so that it does
 * not break inside a word.
 */
@Composable
fun WholeText(text: String, modifier: Modifier = Modifier, style: TextStyle = LocalTextStyle.current) {
    if (text.any(Char::isWhitespace) || text.length > LONGEST_WORD) return Text(text, modifier, style = style)
    BoxWithConstraints(modifier) {
        val part = partOfLine(text, style)
        Text(text, style = if (part > SMALLEST) smaller(style, part) else style)
    }
}

/** A few words in one line. When they are a little longer they get smaller. */
@Composable
fun LineText(text: String, style: TextStyle, color: Color, modifier: Modifier = Modifier) =
    BoxWithConstraints(modifier) {
        val part = partOfLine(text, style).coerceAtLeast(SMALLEST)
        Text(text, color = color, maxLines = 1, overflow = TextOverflow.Ellipsis, style = smaller(style, part))
    }

/** How much of the [text] has room in one line, as a part of 1. */
@Composable
private fun BoxWithConstraintsScope.partOfLine(text: String, style: TextStyle): Float {
    val measurer = rememberTextMeasurer()
    val room = constraints.maxWidth.toFloat()
    val density = LocalDensity.current
    return remember(text, room, style, density) {
        room / measurer.measure(text, style, softWrap = false, maxLines = 1).size.width
    }
}

/** The phone makes large text larger by another factor than small text, so the size is counted in what it shows. */
@Composable
private fun smaller(style: TextStyle, part: Float): TextStyle {
    if (part >= 1) return style
    return with(LocalDensity.current) { style.copy(fontSize = (style.fontSize.toDp() * part * 0.98f).toSp()) }
}

private const val LONGEST_WORD = 60
private const val SMALLEST = 0.75f
