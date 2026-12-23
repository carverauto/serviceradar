package com.serviceradar.mobile.tabs

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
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
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.input.ImeAction
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.CatalogView
import com.serviceradar.mobile.appmodel.screens.CatalogView.Row.OfDashboard
import com.serviceradar.mobile.appmodel.screens.CatalogView.Row.OfFolder
import com.serviceradar.mobile.appmodel.screens.FolderScreen
import com.serviceradar.mobile.appmodel.screens.SearchScreen
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.DashboardEntry
import com.serviceradar.mobile.dashboards.PagedList
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.PageRow
import com.serviceradar.mobile.ui.RetryButton
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.TabText

/** What a tap in a list of dashboards does. A null folder is the root. */
class CatalogActions(
    val openFolder: (id: String?, title: String) -> Unit,
    /** Also for a dashboard that runs only in the browser. */
    val openDashboard: (DashboardEntry) -> Unit,
    val setFavorite: (DashboardEntry, Boolean) -> Unit,
)

@Composable
fun FolderContent(
    screen: FolderScreen,
    describe: (ApiException) -> String,
    actions: CatalogActions,
    modifier: Modifier = Modifier,
) {
    val state by screen.list.state.collectAsState()
    Column(modifier) {
        if (screen.id != null) {
            FlowRow {
                Breadcrumb(stringResource(R.string.dashboards)) { actions.openFolder(null, "") }
                for (parent in CatalogView.parents(state)) {
                    Breadcrumb(parent.title) { actions.openFolder(parent.id, parent.title) }
                }
            }
        }
        Catalog(remember(state) { CatalogView.folder(state, describe) }, screen.list, actions)
    }
}

@Composable
private fun Breadcrumb(title: String, onOpen: () -> Unit) = Row(verticalAlignment = Alignment.CenterVertically) {
    TextButton(onOpen) { Text(title) }
    Text("/", Modifier.clearAndSetSemantics {}, color = LocalPalette.current.muted)
}

@Composable
fun SearchContent(
    screen: SearchScreen,
    describe: (ApiException) -> String,
    actions: CatalogActions,
    modifier: Modifier = Modifier,
) {
    val state by screen.list.state.collectAsState()
    val query by screen.query.collectAsState()
    var text by rememberSaveable { mutableStateOf("") }
    val focus = remember { FocusRequester() }
    LaunchedEffect(screen) { if (text.isEmpty()) focus.requestFocus() }
    LaunchedEffect(screen, text) { screen.search(text) }
    Column(modifier) {
        OutlinedTextField(
            value = text,
            onValueChange = { text = it },
            modifier =
                Modifier
                    .fillMaxWidth()
                    .padding(horizontal = LocalPageSide.current)
                    .padding(top = Spacing.small)
                    .focusRequester(focus),
            label = { Text(stringResource(R.string.search)) },
            placeholder = { Text(stringResource(R.string.search_hint)) },
            keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, imeAction = ImeAction.Search),
            singleLine = true,
        )
        Catalog(remember(query, state) { CatalogView.search(query, state, describe) }, screen.list, actions)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Catalog(view: CatalogView, list: PagedList<Int, *>, actions: CatalogActions) {
    val state by list.state.collectAsState()
    view.notice?.let { Notice(it, list::retry) }
    if (view.isLoading) return CenteredProgress()
    PullToRefreshBox(view.isRefreshing, list::refresh, Modifier.fillMaxSize()) {
        LazyColumn(Modifier.fillMaxSize()) {
            view.message?.let { message ->
                item {
                    TabText(message)
                    if (view.canRetry) RetryButton(list::retry)
                }
            }
            for (section in view.sections) section(section, actions)
            if (view.hasMore) {
                item {
                    LaunchedEffect(state.pages) { list.loadMore() }
                    CenteredProgress()
                }
            }
        }
    }
}

private fun LazyListScope.section(section: CatalogView.Section, actions: CatalogActions) {
    item(key = section.title) { SectionHeader(section.title) }
    items(section.rows, key = { it.key }) { CatalogRow(it, actions) }
}

/** A folder, or a dashboard with its star. */
@Composable
internal fun CatalogRow(row: CatalogView.Row, actions: CatalogActions) = when (row) {
    is OfFolder -> PageRow(
        row.title,
        { actions.openFolder(row.folder.id, row.folder.title) },
        detail = row.detail,
        icon = R.drawable.ic_folder,
        iconLabel = stringResource(R.string.folder),
    )

    is OfDashboard -> PageRow(
        row.title,
        { actions.openDashboard(row.entry) },
        detail = listOfNotNull(row.detail, stringResource(R.string.opens_in_browser).takeIf { row.opensInBrowser })
            .joinToString("\n"),
        icon = R.drawable.ic_dashboards,
        trailing = {
            FavoriteButton(row.title, row.entry.isFavorite) { actions.setFavorite(row.entry, it) }
        },
    )
}

/** Says for a screen reader which dashboard it is about, and what a tap does. */
@Composable
fun FavoriteButton(title: String, isFavorite: Boolean, onChange: (Boolean) -> Unit) {
    val label = if (isFavorite) R.string.remove_favorite_label else R.string.favorite_label
    IconButton({ onChange(!isFavorite) }) {
        Icon(
            painterResource(if (isFavorite) R.drawable.ic_favorite else R.drawable.ic_favorite_off),
            stringResource(label, title),
        )
    }
}
