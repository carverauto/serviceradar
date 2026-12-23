package com.serviceradar.mobile.state

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.ui.BackButton
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.RoundButton

/** The field has gone up under the status bar. */
internal val LazyListState.isPastField: Boolean
    @Composable get() {
        val isPast by remember(this) { derivedStateOf { firstVisibleItemIndex > 0 } }
        return isPast
    }

/** The first line of a page. [onBack] is null for a page that stands next to its list. */
@Composable
internal fun PageTop(onBack: (() -> Unit)?) = Box(
    Modifier.statusBarsPadding().padding(horizontal = LocalPageSide.current - 4.dp, vertical = Spacing.xsmall)
        .heightIn(min = if (onBack == null) 12.dp else 48.dp),
) { onBack?.let { RoundButton(R.drawable.ic_back, stringResource(R.string.back), it) } }

/** The way back and the [title], once the page has moved up. */
@Composable
internal fun PinnedTitle(title: String, list: LazyListState, onBack: (() -> Unit)?) {
    if (!list.isPastField) return
    val palette = LocalPalette.current
    Column(Modifier.fillMaxWidth().background(palette.canvas).statusBarsPadding()) {
        Row(
            Modifier.heightIn(min = 56.dp).padding(horizontal = Spacing.xsmall),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            onBack?.let { BackButton(it) }
            Text(
                title,
                Modifier.padding(start = if (onBack == null) LocalPageSide.current - Spacing.xsmall else 0.dp),
                color = palette.ink,
                overflow = TextOverflow.MiddleEllipsis,
                maxLines = 1,
                style = TypeScale.heading,
            )
        }
        HorizontalDivider(color = palette.line)
    }
}
