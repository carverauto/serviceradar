package com.serviceradar.mobile.observe

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.SavedQueryList
import com.serviceradar.mobile.appmodel.screens.SavedQueriesScreen
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.explore.SavedQueries
import com.serviceradar.mobile.explore.SavedQuery
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.ConfirmDialog
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.MessageDialog
import com.serviceradar.mobile.ui.TabText
import java.util.UUID

@Composable
fun SavedQueriesContent(screen: SavedQueriesScreen, place: Place, modifier: Modifier = Modifier) {
    val state by screen.queries.state.collectAsState()
    val queries = state.queries
    // The query that a dialog is about.
    var renamed by rememberSaveable { mutableStateOf<UUID?>(null) }
    var deleted by rememberSaveable { mutableStateOf<UUID?>(null) }
    when {
        queries == null && state.isUnreadable -> Column(modifier) {
            TabText(stringResource(R.string.queries_unreadable))
            LinkButton(stringResource(R.string.delete_all), screen.queries::deleteAll)
        }

        queries == null -> CenteredProgress(modifier)

        queries.isEmpty() -> TabText(stringResource(R.string.no_saved_queries), modifier)

        else -> LazyColumn(modifier.fillMaxSize()) {
            items(queries, key = { it.id }) { query ->
                QueryRow(
                    query,
                    onOpen = { place.screens.openQuery(place.tab, query.text) },
                    onRename = { renamed = query.id },
                    onDelete = { deleted = query.id },
                )
                HorizontalDivider()
            }
        }
    }
    queries?.find { it.id == renamed }?.let { query ->
        NameDialog(
            R.string.rename,
            query.name,
            isTaken = { it != query.name && state.named(it) != null },
            onName = { screen.queries.rename(query.id, it) },
            onClose = { renamed = null },
        )
    }
    queries?.find { it.id == deleted }?.let { query ->
        ConfirmDialog(
            stringResource(R.string.delete_query_title, query.name),
            query.text,
            stringResource(R.string.delete),
            onConfirm = { screen.queries.delete(query.id) },
            onClose = { deleted = null },
        )
    }
    NotSaved(screen.queries)
}

@Composable
private fun QueryRow(query: SavedQuery, onOpen: () -> Unit, onRename: () -> Unit, onDelete: () -> Unit) = Column {
    Column(
        Modifier
            .clickable(onClick = onOpen)
            .fillMaxWidth()
            .padding(horizontal = LocalPageSide.current, vertical = Spacing.small),
    ) {
        Text(query.name)
        Text(
            query.text,
            color = LocalPalette.current.muted,
            fontFamily = FontFamily.Monospace,
            overflow = TextOverflow.Ellipsis,
            maxLines = 2,
            style = MaterialTheme.typography.bodySmall,
        )
    }
    Row {
        LinkButton(stringResource(R.string.rename), onRename)
        LinkButton(stringResource(R.string.delete), onDelete)
    }
}

/** Asks for a name, and once more when a query has it already. */
@Composable
internal fun SaveDialog(queries: SavedQueryList, text: String, onClose: () -> Unit) {
    val state by queries.state.collectAsState()
    var replacing by rememberSaveable { mutableStateOf<String?>(null) }
    val name = replacing
    if (name == null) {
        NameDialog(
            R.string.save,
            first = "",
            isTaken = { false },
            onName = {
                if (state.named(it) != null) {
                    replacing = it
                } else {
                    queries.save(it, text)
                    onClose()
                }
            },
            onClose = {},
            onCancel = onClose,
        )
    } else {
        ConfirmDialog(
            stringResource(R.string.replace_query_title, name),
            text,
            stringResource(R.string.replace),
            onConfirm = { queries.save(name, text) },
            onClose,
        )
    }
}

/** [onClose] follows a name, and [onCancel] none. */
@Composable
private fun NameDialog(
    confirm: Int,
    first: String,
    isTaken: (String) -> Boolean,
    onName: (String) -> Unit,
    onClose: () -> Unit,
    onCancel: () -> Unit = onClose,
) {
    var typed by rememberSaveable { mutableStateOf(first) }
    val name = SavedQueries.name(typed)
    val isNameTaken = name != null && isTaken(name)
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    AlertDialog(
        onDismissRequest = onCancel,
        confirmButton = {
            TextButton(
                {
                    name?.let(onName)
                    onClose()
                },
                enabled = name != null && !isNameTaken,
            ) { Text(stringResource(confirm)) }
        },
        dismissButton = { TextButton(onCancel) { Text(stringResource(R.string.cancel)) } },
        text = {
            OutlinedTextField(
                value = typed,
                onValueChange = { typed = it },
                modifier = Modifier.focusRequester(focus),
                label = { Text(stringResource(R.string.query_name)) },
                supportingText = {
                    Text(stringResource(if (isNameTaken) R.string.query_name_taken else R.string.query_name_hint))
                },
                singleLine = true,
            )
        },
    )
}

/** Says why the last change is not on this phone. */
@Composable
internal fun NotSaved(queries: SavedQueryList) {
    val reason = queries.state.collectAsState().value.notSaved ?: return
    val text =
        when (reason) {
            SavedQueryList.NotSaved.FULL -> R.string.queries_full
            SavedQueryList.NotSaved.UNREADABLE -> R.string.queries_unreadable
            SavedQueryList.NotSaved.STORAGE -> R.string.query_not_saved
        }
    MessageDialog(stringResource(R.string.query_not_saved_title), stringResource(text), queries::dismissNotSaved)
}
