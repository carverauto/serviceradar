package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.padding
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.ObserveItem
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.appmodel.screens.AlertsScreen
import com.serviceradar.mobile.appmodel.screens.CameraListScreen
import com.serviceradar.mobile.appmodel.screens.CameraScreen
import com.serviceradar.mobile.appmodel.screens.DashboardScreen
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.appmodel.screens.EditorScreen
import com.serviceradar.mobile.appmodel.screens.ExploreScreen
import com.serviceradar.mobile.appmodel.screens.FolderScreen
import com.serviceradar.mobile.appmodel.screens.HomeScreen
import com.serviceradar.mobile.appmodel.screens.InterfaceScreen
import com.serviceradar.mobile.appmodel.screens.InterfacesScreen
import com.serviceradar.mobile.appmodel.screens.ListScreen
import com.serviceradar.mobile.appmodel.screens.RecordScreen
import com.serviceradar.mobile.appmodel.screens.ResultScreen
import com.serviceradar.mobile.appmodel.screens.SavedQueriesScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.appmodel.screens.SearchScreen
import com.serviceradar.mobile.appmodel.screens.TraceScreen
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.DeviceView
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.tabs.FavoriteButton

/** The pages about the state of the installation begin at the top of the screen. */
val Screen.hasOwnTop: Boolean
    get() = this is HomeScreen || this is AlertsScreen || this is AlertScreen

/** The top of all other pages. [onBack] is null on the first page of a [tab]. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ScreenTop(tab: Tab, screen: Screen?, screens: Screens, onBack: (() -> Unit)?, account: @Composable () -> Unit) {
    val canvas = LocalPalette.current.canvas
    TopAppBar(
        title = {
            Text(
                title(tab, screen),
                // The bar keeps 16 dp free by itself.
                Modifier.padding(start = if (onBack == null) LocalPageSide.current - 16.dp else 0.dp)
                    .semantics { heading() },
                overflow = TextOverflow.Ellipsis,
                maxLines = 1,
                style = if (onBack == null) TypeScale.pageTitle else TypeScale.title,
            )
        },
        navigationIcon = { onBack?.let { BackButton(it) } },
        actions = {
            ScreenActions(tab, screen, screens)
            if (onBack == null) account()
        },
        colors = TopAppBarDefaults.topAppBarColors(canvas, canvas),
    )
}

@Composable
fun BackButton(onBack: () -> Unit) =
    IconButton(onBack) { Icon(painterResource(R.drawable.ic_back), stringResource(R.string.back)) }

@Composable
private fun ScreenActions(tab: Tab, screen: Screen?, screens: Screens) {
    when (screen) {
        is FolderScreen -> IconButton({ screens.openSearch(tab) }) {
            Icon(painterResource(R.drawable.ic_search), stringResource(R.string.search))
        }

        is DashboardScreen -> {
            val dashboard by screen.state.collectAsState()
            dashboard.isFavorite?.let { isFavorite ->
                FavoriteButton(dashboard.title, isFavorite) {
                    screens.setFavorite(screen.type, screen.id, it)
                }
            }
        }

        is ListScreen -> {
            val state by screen.state.collectAsState()
            IconButton({ screens.openEditor(tab, state.text) }) {
                Icon(painterResource(R.drawable.ic_query), stringResource(R.string.edit_query))
            }
        }

        else -> Unit
    }
}

@Composable
private fun title(tab: Tab, screen: Screen?): String {
    val own = when (screen) {
        is DashboardScreen -> screen.state.collectAsState().value.title
        is FolderScreen -> screen.title.ifEmpty { stringResource(R.string.dashboards) }
        is SearchScreen -> stringResource(R.string.search)
        is ListScreen -> screen.list.title
        is ResultScreen -> stringResource(R.string.query_result)
        is DeviceScreen -> deviceTitle(screen)
        is InterfacesScreen -> stringResource(R.string.interfaces)
        is InterfaceScreen -> screen.title
        is RecordScreen -> recordTitle(screen.list)
        is TraceScreen -> stringResource(R.string.trace)
        is EditorScreen -> ObserveItem.Query.title
        is SavedQueriesScreen -> ObserveItem.SavedQueries.title
        is CameraScreen -> screen.title
        is HomeScreen, is AlertsScreen, is AlertScreen, is ExploreScreen, is CameraListScreen, null -> ""
    }
    return own.ifEmpty { stringResource(tab.title) }
}

@Composable
private fun deviceTitle(screen: DeviceScreen): String {
    val identity by screen.identity.state.collectAsState()
    val row = (identity as? PartState.Shown)?.value
    val name = row?.let(DeviceView::title) ?: screen.title
    return name.ifEmpty { stringResource(R.string.device) }
}

@Composable
private fun recordTitle(list: ExploreList): String = when (list) {
    ExploreList.LOGS -> stringResource(R.string.log)
    ExploreList.EVENTS -> stringResource(R.string.event)
    ExploreList.METRICS -> stringResource(R.string.metric)
    ExploreList.FLOWS -> stringResource(R.string.flow)
    ExploreList.DEVICES, ExploreList.ALERTS, ExploreList.TRACES -> list.title
}
