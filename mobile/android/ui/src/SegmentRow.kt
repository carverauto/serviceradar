package com.serviceradar.mobile.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.material3.VerticalDivider
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.design.TypeScale

/** One of a few parts of a page. The parts are equally wide, and below each other in the largest text sizes. */
@Composable
fun SegmentRow(titles: List<String>, chosen: Int, modifier: Modifier = Modifier, onChoose: (Int) -> Unit) {
    val palette = LocalPalette.current
    val isLarge = isLargeText()
    val shape = RoundedCornerShape(24.dp)
    val segment = @Composable { index: Int, inner: Modifier ->
        val isChosen = index == chosen
        Box(
            inner.background(if (isChosen) palette.selected else palette.canvas)
                .selectable(isChosen, role = Role.RadioButton) { onChoose(index) }
                .heightIn(min = 48.dp).padding(horizontal = 2.dp, vertical = 4.dp),
            Alignment.Center,
        ) {
            Text(
                titles[index],
                color = palette.ink,
                fontWeight = if (isChosen) FontWeight.Bold else FontWeight.Medium,
                style = TypeScale.label,
                textAlign = TextAlign.Center,
            )
        }
    }
    val outer = modifier.fillMaxWidth().clip(shape).border(1.dp, palette.outline, shape).selectableGroup()
    if (isLarge) {
        Column(outer) { titles.indices.forEach { segment(it, Modifier.fillMaxWidth()) } }
    } else {
        Row(outer.height(IntrinsicSize.Min)) {
            for (index in titles.indices) {
                if (index > 0) VerticalDivider(color = palette.outline)
                segment(index, Modifier.weight(1f).fillMaxHeight())
            }
        }
    }
}
