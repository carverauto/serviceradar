package com.serviceradar.mobile.panels

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.view.FIRST_ROWS
import com.serviceradar.mobile.dashboards.view.PanelView
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.Status
import com.serviceradar.mobile.ui.LocalPalette

/** From this size on a text gets the whole width. */
private const val LARGE_TEXT = 1.5f

/**
 * One panel. [details] is the row that the user has open, and [onDetails] opens another one or, with null, none.
 * [onOpenInBrowser] is null when the dashboard has no page there. [mapPanel] draws a map.
 */
@Composable
fun PanelCard(
    title: String,
    view: PanelView,
    details: RowView?,
    onDetails: (RowView?) -> Unit,
    onRetry: () -> Unit,
    onOpenInBrowser: (() -> Unit)?,
    modifier: Modifier = Modifier,
    mapPanel: @Composable ColumnScope.(PanelView.Body.Map) -> Unit,
) {
    val palette = LocalPalette.current
    Surface(
        modifier.fillMaxWidth(),
        shape = RoundedCornerShape(Radius.surface),
        color = palette.surface,
        border = BorderStroke(1.dp, palette.line),
    ) {
        Column(Modifier.padding(Spacing.medium), verticalArrangement = Arrangement.spacedBy(Spacing.small)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(title, Modifier.weight(1f).semantics { heading() }, style = MaterialTheme.typography.titleSmall)
                if (view.isLoading) SmallProgress()
            }
            PanelBody(view.body, details, onDetails) { mapPanel(it) }
            for (note in view.notes) Text(note, color = palette.muted, style = MaterialTheme.typography.bodySmall)
            if (view.canRetry) TextButton(onRetry) { Text(stringResource(R.string.try_again)) }
            if ((view.body as? PanelView.Body.Message)?.opensInBrowser == true && onOpenInBrowser != null) {
                TextButton(onOpenInBrowser) { Text(stringResource(R.string.open_in_browser)) }
            }
        }
    }
}

@Composable
private fun SmallProgress() {
    val label = stringResource(R.string.loading)
    CircularProgressIndicator(
        Modifier.size(16.dp).clearAndSetSemantics { contentDescription = label },
        strokeWidth = 2.dp,
    )
}

@Composable
private fun PanelBody(
    body: PanelView.Body,
    details: RowView?,
    onDetails: (RowView?) -> Unit,
    mapPanel: @Composable (PanelView.Body.Map) -> Unit,
) = when (body) {
    PanelView.Body.Empty -> Unit
    is PanelView.Body.Message -> Text(body.text, color = LocalPalette.current.muted)
    is PanelView.Body.Figure -> Figure(body)
    is PanelView.Body.Chart -> LineChartView(body.chart)
    is PanelView.Body.Rows -> Rows(body, details, onDetails)
    is PanelView.Body.Map -> mapPanel(body)
}

@Composable
private fun Figure(figure: PanelView.Body.Figure) {
    val palette = LocalPalette.current
    Column(verticalArrangement = Arrangement.spacedBy(Spacing.xsmall)) {
        Text(figure.text, style = MaterialTheme.typography.displaySmall)
        figure.label?.let { Text(breakable(it), color = palette.muted) }
        figure.status?.let { StatusMark(it.status, it.status.word) }
        figure.meter?.let { meter ->
            val color = figure.status?.let { palette.status(it.status).foreground } ?: palette.brand
            MeterView(meter, color, Modifier.padding(vertical = Spacing.xsmall))
        }
        figure.detail?.let { Text(it, color = palette.muted, style = MaterialTheme.typography.bodySmall) }
        figure.trend?.let { TrendView(it) }
    }
}

/** Lets a name such as host01.example.com break after a dot. Without a place to break, it breaks inside a word. */
private fun breakable(text: String): String = text.replace(".", ".\u200B")

/** A status is its icon and its [word]. The colour only helps. */
@Composable
internal fun StatusMark(status: Status, word: String, modifier: Modifier = Modifier) {
    val colors = LocalPalette.current.status(status)
    Row(
        modifier
            .background(colors.background, RoundedCornerShape(Radius.small))
            .padding(horizontal = Spacing.small, vertical = Spacing.xsmall),
        horizontalArrangement = Arrangement.spacedBy(Spacing.xsmall),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(painterResource(status.icon), contentDescription = null, Modifier.size(16.dp), tint = colors.foreground)
        Text(word, color = colors.foreground, style = MaterialTheme.typography.labelMedium)
    }
}

internal val Severity.status: Status
    get() = when (this) {
        Severity.OK -> Status.OK
        Severity.WARNING -> Status.WARNING
        Severity.CRITICAL -> Status.CRITICAL
        Severity.UNKNOWN -> Status.UNKNOWN
    }

@Composable
private fun Rows(body: PanelView.Body.Rows, details: RowView?, onDetails: (RowView?) -> Unit) {
    var showsAll by rememberSaveable { mutableStateOf(false) }
    val description = body.description
    Column(if (description == null) Modifier else Modifier.semantics { contentDescription = description }) {
        val shown = if (showsAll) body.rows else body.rows.take(FIRST_ROWS)
        shown.forEachIndexed { index, row ->
            if (index > 0) HorizontalDivider()
            RowItem(row, onDetails = { onDetails(row) }.takeIf { row.fields.isNotEmpty() })
        }
        if (shown.size < body.rows.size) {
            TextButton({ showsAll = true }) { Text(stringResource(R.string.show_all, body.rows.size)) }
        }
    }
    details?.let { row -> DetailsDialog(row, onClose = { onDetails(null) }) }
}

/**
 * [onDetails] is null when there is nothing more to say about the row. A row that fills the screen from side
 * to side has an [inset]. One that opens a screen [isShort], because that has all of the text.
 */
@Composable
internal fun RowItem(row: RowView, onDetails: (() -> Unit)?, inset: Dp = 0.dp, isShort: Boolean = false) {
    val palette = LocalPalette.current
    val label = stringResource(R.string.details)
    val action =
        if (onDetails == null) Modifier else Modifier.clickable(onClickLabel = label, onClick = onDetails)
    Column(
        action
            .fillMaxWidth()
            .padding(horizontal = inset, vertical = Spacing.small)
            .semantics(mergeDescendants = true) {},
        verticalArrangement = Arrangement.spacedBy(Spacing.xsmall),
    ) {
        val isLarge = LocalDensity.current.fontScale >= LARGE_TEXT
        val titleLines = if (!isShort) {
            Int.MAX_VALUE
        } else if (isLarge) {
            4
        } else {
            2
        }
        // The largest text has no room for two texts side by side.
        if (isLarge) {
            Text(row.title, overflow = TextOverflow.Ellipsis, maxLines = titleLines)
            RowValue(row)
        } else {
            Row(
                horizontalArrangement = Arrangement.spacedBy(Spacing.small),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(row.title, Modifier.weight(1f), overflow = TextOverflow.Ellipsis, maxLines = titleLines)
                RowValue(row)
            }
        }
        row.detail?.let {
            Text(
                it,
                color = palette.muted,
                overflow = TextOverflow.Ellipsis,
                maxLines = if (isShort && !isLarge) 1 else Int.MAX_VALUE,
                style = MaterialTheme.typography.bodySmall,
            )
        }
        row.bar?.let { BarView(it) }
    }
}

@Composable
private fun RowValue(row: RowView) {
    val status = row.status?.status
    if (status == null) {
        row.value?.let { Text(it, color = LocalPalette.current.muted) }
    } else {
        StatusMark(status, row.value ?: status.word)
    }
}

@Composable
internal fun DetailsDialog(row: RowView, onClose: () -> Unit) = AlertDialog(
    onDismissRequest = onClose,
    confirmButton = { TextButton(onClose) { Text(stringResource(R.string.ok)) } },
    title = { Text(row.title) },
    text = {
        Column(
            Modifier.verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(Spacing.small),
        ) {
            Fields(row)
        }
    },
)

@Composable
internal fun Fields(row: RowView) {
    for (field in row.fields) {
        Column(Modifier.semantics(mergeDescendants = true) {}) {
            Text(field.label, color = LocalPalette.current.muted, style = MaterialTheme.typography.bodySmall)
            Text(field.value)
        }
    }
}
