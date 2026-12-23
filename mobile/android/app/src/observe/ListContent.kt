package com.serviceradar.mobile.observe

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.ListScreen
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.view.label
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.explore.ExploreQuery
import com.serviceradar.mobile.explore.Group
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.row
import com.serviceradar.mobile.panels.Choice
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.rememberFormats

/** A list with its search field and filters. */
@Composable
fun ListContent(screen: ListScreen, place: Place, modifier: Modifier = Modifier) {
    val state by screen.state.collectAsState()
    val pages = screen.rows.state.collectAsState().value.pages
    val formats = rememberFormats()
    val edit = { place.screens.openEditor(place.tab, state.text) }
    RowsContent(
        screen.rows,
        read = { row, loadedAt -> screen.list.row(row, formats, loadedAt) },
        empty = screen.list.emptyText(state.query),
        place,
        modifier,
        refreshes = true,
        onEditQuery = edit,
        onOpen = { place.screens.openRow(place.tab, screen.list, it) },
    ) {
        item { QueryLine(state.text, edit) }
        item {
            when (val query = state.query) {
                null -> CustomQuery(screen::reset)
                else -> Filters(screen, query)
            }
        }
        RowList.note(state.text, pages)?.let { item { Note(it) } }
    }
}

/** What the server gets. A tap opens it as text. */
@Composable
internal fun QueryLine(text: String, onEdit: () -> Unit) = Column(
    Modifier
        .clickable(onClickLabel = stringResource(R.string.edit_query), onClick = onEdit)
        .fillMaxWidth()
        .padding(horizontal = Spacing.medium, vertical = Spacing.small),
) {
    Text(
        stringResource(R.string.query),
        color = LocalPalette.current.muted,
        style = MaterialTheme.typography.bodySmall,
    )
    Text(
        text,
        fontFamily = FontFamily.Monospace,
        overflow = TextOverflow.Ellipsis,
        maxLines = 2,
        style = MaterialTheme.typography.bodySmall,
    )
}

@Composable
private fun CustomQuery(onReset: () -> Unit) = FlowRow(
    Modifier.padding(horizontal = Spacing.medium),
    horizontalArrangement = Arrangement.spacedBy(Spacing.small),
    itemVerticalAlignment = Alignment.CenterVertically,
) {
    Text(stringResource(R.string.custom_query))
    TextButton(onReset) { Text(stringResource(R.string.reset_filters)) }
}

@Composable
private fun Filters(screen: ListScreen, query: ExploreQuery) = Column(
    Modifier.padding(horizontal = Spacing.medium),
    verticalArrangement = Arrangement.spacedBy(Spacing.small),
) {
    val state by screen.state.collectAsState()
    SearchField(screen.list.search.placeholder, state.typed, { screen.state.value.typed }, state.hint, screen::search)
    FlowRow(
        horizontalArrangement = Arrangement.spacedBy(Spacing.small),
        verticalArrangement = Arrangement.spacedBy(Spacing.xsmall),
    ) {
        query.scope?.let { scope ->
            val remove = "${stringResource(R.string.remove)} ${scope.label}"
            OutlinedButton(screen::removeScope, Modifier.semantics { contentDescription = remove }) {
                Text(scope.label, Modifier.weight(1f, fill = false))
                Icon(
                    painterResource(R.drawable.ic_close),
                    contentDescription = null,
                    Modifier.padding(start = Spacing.xsmall),
                )
            }
        }
        for (group in screen.list.groups) {
            GroupChip(group, query.choices[group.title]) { screen.choose(group, it) }
        }
        query.time?.let { time ->
            Choice(stringResource(R.string.time_range), time, TimeRange.entries, { it.label }) { screen.choose(it) }
        }
    }
}

/** A chip with one choice of [group]. The first one in its menu takes the choice back. */
@Composable
internal fun GroupChip(group: Group, chosen: String?, onChoose: (String?) -> Unit) {
    val none = group.none ?: stringResource(R.string.any)
    val label = if (chosen == null) group.title else stringResource(R.string.choice, group.title, chosen)
    Choice(group.title, chosen, listOf(null) + group.choices.map { it.title }, { it ?: none }, label, onChoose)
}

/** [typed] is what the model has, and [latest] reads it at any moment. */
@Composable
internal fun SearchField(
    label: String,
    typed: String,
    latest: () -> String,
    hint: String? = null,
    onSearch: (String) -> Unit,
) {
    var shown by rememberSaveable { mutableStateOf(typed) }
    // Only a reset changes the text without the user.
    LaunchedEffect(typed) { shown = latest() }
    OutlinedTextField(
        value = shown,
        onValueChange = {
            shown = it
            onSearch(it)
        },
        modifier = Modifier.fillMaxWidth(),
        // A placeholder would show only once the field has the focus.
        label = { Text(label) },
        supportingText = hint?.let { { Text(it) } },
        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Search),
        singleLine = true,
    )
}
