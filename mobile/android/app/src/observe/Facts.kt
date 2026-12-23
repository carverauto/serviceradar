package com.serviceradar.mobile.observe

import android.content.ClipData
import android.content.ClipboardManager
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.state.PageLink
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.isLargeText
import kotlinx.coroutines.delay

/** All that is known about a thing. Two short facts stand beside each other, and each value can be copied. */
@Composable
internal fun Facts(fields: List<RowView.Field>) {
    SectionHeader(stringResource(R.string.facts)) { CopyAll(fields) }
    if (isLargeText()) return FieldList(fields)
    SelectionContainer {
        Column(
            Modifier.padding(horizontal = LocalPageSide.current).padding(top = Spacing.xsmall),
            Arrangement.spacedBy(14.dp),
        ) {
            for (line in linesOf(fields)) {
                Row(horizontalArrangement = Arrangement.spacedBy(Spacing.medium)) {
                    for (field in line) Box(Modifier.weight(1f)) { FieldItem(field) }
                    if (line.size == 1 && !line.single().isLong) Spacer(Modifier.weight(1f))
                }
            }
        }
    }
}

/** So many letters without a space have room in half of the page. */
private const val MOST_LETTERS = 17

private val RowView.Field.isLong: Boolean
    get() = value.split(' ').any { it.length > MOST_LETTERS }

/** A long value has a line of its own, because no name breaks in its middle. */
private fun linesOf(fields: List<RowView.Field>): List<List<RowView.Field>> {
    val lines = mutableListOf<List<RowView.Field>>()
    for (field in fields) {
        val last = lines.lastOrNull()?.singleOrNull()
        val isAlone = last == null || last.isLong || field.isLong
        if (isAlone) lines += listOf(field) else lines[lines.lastIndex] = listOfNotNull(last, field)
    }
    return lines
}

@Composable
private fun CopyAll(fields: List<RowView.Field>) {
    val context = LocalContext.current
    var copies by remember { mutableIntStateOf(0) }
    LaunchedEffect(copies) {
        if (copies > 0) {
            delay(COPIED_MILLIS)
            copies = 0
        }
    }
    val text = stringResource(if (copies == 0) R.string.copy_all else R.string.copied)
    PageLink(
        text,
        {
            val all = fields.joinToString("\n") { "${it.label}: ${it.value}" }
            context.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText(null, all))
            copies++
        },
        Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        isAtEnd = true,
    )
}

private const val COPIED_MILLIS = 2_000L
