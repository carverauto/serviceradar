package com.serviceradar.mobile.tabs

import androidx.compose.foundation.clickable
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
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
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
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.screens.CatalogView
import com.serviceradar.mobile.appmodel.screens.CatalogView.Row.OfDashboard
import com.serviceradar.mobile.appmodel.screens.CatalogView.Row.OfFolder
import com.serviceradar.mobile.appmodel.screens.FavoritesScreen
import com.serviceradar.mobile.appmodel.screens.FolderScreen
import com.serviceradar.mobile.appmodel.screens.SearchScreen
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.DashboardEntry
import com.serviceradar.mobile.dashboards.PagedList
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.TabText

/** What a tap in a list of dashboards does. A null folder is the root. */
class CatalogActions(
    val openFolder: (id: String?, title: String) -> Unit,
    /** Also for a dashboard that runs only in the browser. */
    val openDashboard: (DashboardEntry) -> Unit,
    val setFavorite: (DashboardEntry, Boolean) -> Unit,
    val openHomePage: () -> Unit,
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

/** The start of the Home tab when the home dashboard is not one that the app shows. */
@Composable
fun FavoritesContent(
    screen: FavoritesScreen,
    describe: (ApiException) -> String,
    actions: CatalogActions,
    modifier: Modifier = Modifier,
) {
    val state by screen.list.state.collectAsState()
    val view = remember(state) { CatalogView.favorites(state, describe) }
    Column(modifier) {
        screen.link?.let { link ->
            ListItem(
                Modifier.clickable(onClick = actions.openHomePage),
                overlineContent = { Text(stringResource(R.string.home_dashboard)) },
                supportingContent = { Text(stringResource(R.string.opens_in_browser)) },
                trailingContent = { Icon(painterResource(R.drawable.ic_open_in_browser), contentDescription = null) },
            ) { Text(link.title) }
        }
        Catalog(view, screen.list, actions)
    }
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
                    .padding(horizontal = Spacing.medium)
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

@Composable
private fun Notice(text: String, onRetry: () -> Unit) = Column {
    Text(text, Modifier.padding(horizontal = Spacing.medium), color = LocalPalette.current.muted)
    RetryButton(onRetry)
}

@Composable
private fun RetryButton(onRetry: () -> Unit) = TextButton(onRetry, Modifier.padding(horizontal = Spacing.small)) {
    Text(stringResource(R.string.try_again))
}

private fun LazyListScope.section(section: CatalogView.Section, actions: CatalogActions) {
    item(key = section.title) {
        Text(
            section.title,
            Modifier
                .padding(start = Spacing.medium, end = Spacing.medium, top = Spacing.medium)
                .semantics { heading() },
            style = MaterialTheme.typography.titleSmall,
        )
    }
    items(section.rows, key = { it.key }) { row ->
        when (row) {
            is OfFolder -> FolderRow(row) { actions.openFolder(row.folder.id, row.folder.title) }
            is OfDashboard -> DashboardRow(row, actions)
        }
    }
}

@Composable
private fun FolderRow(row: OfFolder, onOpen: () -> Unit) = ListItem(
    Modifier.clickable(onClick = onOpen),
    leadingContent = { Icon(painterResource(R.drawable.ic_folder), stringResource(R.string.folder)) },
    supportingContent = row.detail?.let { { Text(it) } },
) { Text(row.title) }

@Composable
private fun DashboardRow(row: OfDashboard, actions: CatalogActions) = ListItem(
    Modifier.clickable { actions.openDashboard(row.entry) },
    leadingContent = { Icon(painterResource(R.drawable.ic_dashboards), contentDescription = null) },
    supportingContent = {
        Column {
            row.detail?.let { Text(it) }
            if (row.opensInBrowser) Text(stringResource(R.string.opens_in_browser))
        }
    },
    trailingContent = { FavoriteButton(row.title, row.entry.isFavorite) { actions.setFavorite(row.entry, it) } },
) { Text(row.title) }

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
