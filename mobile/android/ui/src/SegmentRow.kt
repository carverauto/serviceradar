package com.serviceradar.mobile.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.VerticalDivider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.TypeScale

/** The room for the sign of the chosen segment, and what is free beside the words. */
private val CHECK = 18.dp
private val INSIDE = 8.dp

/** One of a few parts of a page. The parts are equally wide if their words allow it, and below each other in the largest text sizes. */
@Composable
fun SegmentRow(titles: List<String>, chosen: Int, modifier: Modifier = Modifier, onChoose: (Int) -> Unit) =
    BoxWithConstraints(modifier.fillMaxWidth()) {
        val palette = LocalPalette.current
        val isLarge = isLargeText()
        val shape = RoundedCornerShape(24.dp)
        val measurer = rememberTextMeasurer()
        val density = LocalDensity.current
        val (widest, words) = remember(titles, density) {
            val width = { text: String ->
                measurer.measure(text, TypeScale.label.copy(fontWeight = FontWeight.Bold)).size.width
            }
            titles.maxOf(width) to titles.map { it.split(' ').maxOf(width) }
        }
        // The other words do not move, because the room for the sign is there or not for all of them.
        val free = maxWidth / titles.size - with(density) { widest.toDp() }
        val hasCheck = isLarge || free >= CHECK + INSIDE * 2
        // When a word has no room in equal parts, each part is as wide as its longest word needs. No word breaks.
        val needs = with(density) { words.map { it.toDp() + INSIDE } }
        val isEven = needs.all { it <= maxWidth / titles.size }
        val inside = if (isLarge || free >= INSIDE * 2) INSIDE else INSIDE / 2
        val segment = @Composable { index: Int, inner: Modifier ->
            val isChosen = index == chosen
            Row(
                inner.background(if (isChosen) palette.brand.copy(alpha = 0.2f) else palette.canvas)
                    .selectable(isChosen, role = Role.RadioButton) { onChoose(index) }
                    .heightIn(min = 48.dp).padding(horizontal = inside, vertical = 4.dp),
                Arrangement.spacedBy(2.dp, Alignment.CenterHorizontally),
                Alignment.CenterVertically,
            ) {
                if (isChosen && hasCheck) {
                    Icon(
                        painterResource(R.drawable.ic_check),
                        contentDescription = null,
                        Modifier.size(16.dp),
                        palette.ink,
                    )
                }
                Text(
                    titles[index],
                    color = palette.ink,
                    fontWeight = if (isChosen) FontWeight.Bold else FontWeight.Medium,
                    style = TypeScale.label,
                    textAlign = TextAlign.Center,
                )
            }
        }
        val outer = Modifier.fillMaxWidth().clip(shape).border(1.dp, palette.outline, shape).selectableGroup()
        if (isLarge) {
            Column(outer) { titles.indices.forEach { segment(it, Modifier.fillMaxWidth()) } }
        } else {
            Row(outer.height(IntrinsicSize.Min)) {
                for (index in titles.indices) {
                    if (index > 0) VerticalDivider(color = palette.outline)
                    segment(index, Modifier.weight(if (isEven) 1f else needs[index].value).fillMaxHeight())
                }
            }
        }
    }
