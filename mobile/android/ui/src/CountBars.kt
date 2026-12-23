package com.serviceradar.mobile.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale

/** A number with a name. [text] is the number as it is written. */
data class CountBar(val name: String, val count: Int, val text: String)

/**
 * Numbers with a name each, without times. Only what is still open runs off the screen, so no bar does. [isFault] says
 * that they count what is broken.
 */
@Composable
fun CountBars(items: List<CountBar>, modifier: Modifier = Modifier, isFault: Boolean = true) {
    val side = LocalPageSide.current
    val isLarge = isLargeText()
    val most = items.maxOfOrNull { it.count } ?: return
    val style = TypeScale.detail.copy(fontWeight = FontWeight.Bold, fontFeatureSettings = "tnum")
    val measurer = rememberTextMeasurer()
    // As wide as the widest, so that no number is ever cut.
    val numberWidth = with(LocalDensity.current) {
        items.maxOf { measurer.measure(it.text, style).size.width }.toDp() +
            1.dp
    }
    val color = if (isFault) LocalTone.current.critical else LocalTone.current.outline
    val space = Arrangement.spacedBy(if (isLarge) Spacing.small else 12.dp)
    Column(modifier.fillMaxWidth().padding(horizontal = side), space) {
        for (item in items) {
            if (isLarge) {
                Text("${item.name}: ${item.text}", style = TypeScale.body)
            } else {
                Bar(item, item.count.toFloat() / maxOf(1, most), color) {
                    Text(item.text, Modifier.width(numberWidth), maxLines = 1, style = style, textAlign = TextAlign.End)
                }
            }
        }
    }
}

@Composable
private fun Bar(item: CountBar, part: Float, color: Color, number: @Composable () -> Unit) = Row(
    Modifier.semantics(mergeDescendants = true) {},
    Arrangement.spacedBy(12.dp),
    Alignment.CenterVertically,
) {
    Text(
        item.name,
        Modifier.weight(0.42f),
        fontWeight = FontWeight.Medium,
        style = TypeScale.detail,
    )
    number()
    Box(Modifier.weight(0.58f)) {
        val shape = RoundedCornerShape(Radius.bar)
        Box(Modifier.fillMaxWidth(maxOf(0.02f, part)).height(18.dp).background(color, shape))
    }
}
