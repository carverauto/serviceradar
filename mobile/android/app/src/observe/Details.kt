package com.serviceradar.mobile.observe

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.dashboards.view.label
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.explore.LongText
import com.serviceradar.mobile.explore.Part
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.panels.RowItem
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.WholeText
import com.serviceradar.mobile.ui.drawing.withWholeUnits

/** The sections of one thing. Each one loads when the user scrolls to it. [onRefresh] is null when nothing can change. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun DetailPage(onRefresh: (() -> Unit)?, modifier: Modifier, sections: LazyListScope.() -> Unit) {
    val page = @Composable { LazyColumn(Modifier.fillMaxSize(), content = sections) }
    // Each section shows its own progress, so the pull has none.
    if (onRefresh == null) {
        Column(modifier) { page() }
    } else {
        PullToRefreshBox(isRefreshing = false, onRefresh, modifier.fillMaxSize()) { page() }
    }
}

/** A part of a screen below its [title]. */
@Composable
internal fun Section(title: String?, modifier: Modifier = Modifier, content: @Composable ColumnScope.() -> Unit) =
    Column(modifier.padding(bottom = Spacing.small), Arrangement.spacedBy(Spacing.xsmall)) {
        title?.let { SectionHeader(it) }
        content()
    }

/** What [part] has, and loads it when it is seen first. Without an [empty] text nothing stands for nothing. */
@Composable
internal fun <T : Any> PartContent(
    part: Part<T>,
    describe: (ApiException) -> String,
    empty: String?,
    content: @Composable (T) -> Unit,
) {
    LaunchedEffect(part) { part.show() }
    when (val state = part.state.collectAsState().value) {
        PartState.Loading -> CenteredProgress()

        PartState.Empty -> empty?.let { Text(it, Modifier.padding(horizontal = LocalPageSide.current)) }

        is PartState.Failed -> Notice(describe(state.error), part::refresh)

        is PartState.Shown -> {
            state.failure?.let { Notice(describe(it), part::refresh) }
            content(state.value)
        }
    }
}

/** Each value can be selected and copied. A long one starts with a part of it. */
@Composable
internal fun FieldList(fields: List<RowView.Field>) = SelectionContainer {
    Column(
        Modifier.padding(horizontal = LocalPageSide.current),
        verticalArrangement = Arrangement.spacedBy(Spacing.small),
    ) {
        for (field in fields) FieldItem(field)
    }
}

@Composable
internal fun FieldItem(field: RowView.Field) = Column {
    val text = remember(field.value) { LongText(field.value) }
    var showsAll by rememberSaveable { mutableStateOf(false) }
    Column(Modifier.semantics(mergeDescendants = true) {}) {
        Text(field.label, color = LocalPalette.current.muted, style = MaterialTheme.typography.bodySmall)
        WholeText((text.start.takeIf { !showsAll } ?: text.text).withWholeUnits)
    }
    if (text.start != null && !showsAll) {
        TextButton({ showsAll = true }) { Text(stringResource(R.string.show_all_text)) }
    }
}

/** Goes to something else that has to do with what is shown. */
@Composable
internal fun LinkButton(text: String, onOpen: () -> Unit) = // The button has 12 dp around its text.
    TextButton(onOpen, Modifier.padding(horizontal = LocalPageSide.current - 12.dp)) { Text(text) }

/** Null for a thing that has no page there. */
@Composable
internal fun BrowserButton(page: WebPath?, place: Place) {
    page?.let { LinkButton(stringResource(R.string.open_in_browser)) { place.openPage(it) } }
}

/** A few rows as a part of a screen. */
@Composable
internal fun Rows(rows: List<RowView>, onOpen: ((index: Int) -> Unit)? = null) = Column {
    rows.forEachIndexed { index, row ->
        if (index > 0) HorizontalDivider()
        RowItem(row, onOpen?.let { open -> { open(index) } }, inset = LocalPageSide.current, isShort = onOpen != null)
    }
}
