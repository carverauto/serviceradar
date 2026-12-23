package com.serviceradar.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.Density
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.repeatOnLifecycle
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.Availability
import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.appmodel.ObserveItem
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.appmodel.screens.CameraListScreen
import com.serviceradar.mobile.appmodel.screens.CameraScreen
import com.serviceradar.mobile.appmodel.screens.DashboardScreen
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.appmodel.screens.EditorScreen
import com.serviceradar.mobile.appmodel.screens.FavoritesScreen
import com.serviceradar.mobile.appmodel.screens.FolderScreen
import com.serviceradar.mobile.appmodel.screens.InterfaceScreen
import com.serviceradar.mobile.appmodel.screens.InterfacesScreen
import com.serviceradar.mobile.appmodel.screens.ListScreen
import com.serviceradar.mobile.appmodel.screens.NoDashboardsScreen
import com.serviceradar.mobile.appmodel.screens.ObserveScreen
import com.serviceradar.mobile.appmodel.screens.RecordScreen
import com.serviceradar.mobile.appmodel.screens.ResultScreen
import com.serviceradar.mobile.appmodel.screens.SavedQueriesScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.appmodel.screens.SearchScreen
import com.serviceradar.mobile.appmodel.screens.TraceScreen
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.view.showsGrid
import com.serviceradar.mobile.explore.DeviceView
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.observe.AlertContent
import com.serviceradar.mobile.observe.DeviceContent
import com.serviceradar.mobile.observe.EditorContent
import com.serviceradar.mobile.observe.InterfaceContent
import com.serviceradar.mobile.observe.InterfacesContent
import com.serviceradar.mobile.observe.ListContent
import com.serviceradar.mobile.observe.ObserveContent
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.observe.RecordContent
import com.serviceradar.mobile.observe.ResultContent
import com.serviceradar.mobile.observe.SavedQueriesContent
import com.serviceradar.mobile.observe.TraceContent
import com.serviceradar.mobile.panels.DashboardContent
import com.serviceradar.mobile.panels.MapLinks
import com.serviceradar.mobile.platform.LocalPictureInPicture
import com.serviceradar.mobile.platform.openInBrowser
import com.serviceradar.mobile.tabs.CatalogActions
import com.serviceradar.mobile.tabs.FavoriteButton
import com.serviceradar.mobile.tabs.FavoritesContent
import com.serviceradar.mobile.tabs.FolderContent
import com.serviceradar.mobile.tabs.SearchContent
import com.serviceradar.mobile.video.CameraContent
import com.serviceradar.mobile.video.CameraListContent

/**
 * The tabs of the installation the user is signed in to. While it [isCovered] by another screen,
 * nothing loads.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ShellScreen(state: AppState.Ready, isCovered: Boolean, onOpen: (Feature) -> Unit, onAdd: () -> Unit) {
    val screens = state.screens
    val paths by screens.paths.collectAsState()
    val saved = rememberSaveableStateHolder()
    var chosen by rememberSaveable { mutableStateOf(Tab.HOME) }
    // A refresh can take the permission for the chosen tab away.
    val tab = chosen.takeIf { it in state.areas.tabs } ?: Tab.HOME
    val path = paths[tab].orEmpty().takeIf { state.areas[tab] == Availability.AVAILABLE }.orEmpty()
    // Then there is room for the picture alone.
    val isSmall = LocalPictureInPicture.current.isActive
    val shown = if (isSmall) path.takeLast(1) else shownTogether(path)
    val screen = path.lastOrNull()
    val back = { screens.back(tab) }.takeIf { path.size > 1 }

    BackHandler(enabled = back != null) { back?.invoke() }
    FavoriteNotSaved(screens, state.installation.displayName)
    AlertResult(screens, state.installation.displayName)
    Scaffold(
        topBar = {
            if (isSmall) return@Scaffold
            TopAppBar(
                title = { Text(title(tab, screen)) },
                navigationIcon = {
                    back?.let {
                        IconButton(it) { Icon(painterResource(R.drawable.ic_back), stringResource(R.string.back)) }
                    }
                },
                actions = {
                    ScreenActions(tab, screen, state)
                    if (back == null) AccountMenu(state, onOpen, onAdd)
                },
            )
        },
        bottomBar = {
            // On a phone on its side, a camera gets this place too.
            val isLow = LocalConfiguration.current.screenHeightDp < LOW_SCREEN_DP
            if (isSmall || (isLow && screen is CameraScreen)) return@Scaffold
            NavigationBar {
                for (each in state.areas.tabs) {
                    NavigationBarItem(
                        selected = each == tab,
                        onClick = { chosen = each },
                        // The label names the tab.
                        icon = { Icon(painterResource(each.icon), contentDescription = null) },
                        label = { TabLabel(stringResource(each.title)) },
                    )
                }
            }
        },
    ) { padding ->
        val modifier = Modifier.padding(padding).consumeWindowInsets(padding)
        if (screen == null) TabContent(tab, state, modifier)
        Row(modifier) {
            for (each in shown) {
                key(each.key) {
                    Box(Modifier.weight(if (each == screen) CAMERA_WIDTH else LIST_WIDTH)) {
                        // The place in a list stays while the user is on a screen after it.
                        saved.SaveableStateProvider(each.key) {
                            ScreenContent(each, opened = screen, tab, state, isCovered)
                        }
                    }
                }
            }
        }
    }
}

private const val LOW_SCREEN_DP = 480

/** The parts of the width that a camera and its list get next to each other. */
private const val CAMERA_WIDTH = 3f
private const val LIST_WIDTH = 2f

/** The screens at the end of [path] that are seen at once. A tablet shows the list next to a camera of it. */
@Composable
private fun shownTogether(path: List<Screen>): List<Screen> {
    val narrow = LocalConfiguration.current.smallestScreenWidthDp
    val hasRoom = showsGrid(narrow.toFloat(), LocalDensity.current.fontScale)
    val last = path.takeLast(2)
    val isCamera = last.firstOrNull() is CameraListScreen && last.last() is CameraScreen
    return if (hasRoom && isCamera) last else path.takeLast(1)
}

/** Five names fit side by side only in their usual size. iOS does not enlarge them either. */
@Composable
private fun TabLabel(name: String) {
    val density = LocalDensity.current
    CompositionLocalProvider(LocalDensity provides Density(density.density, minOf(density.fontScale, 1f))) {
        Text(name, maxLines = 1)
    }
}

/** A tab that the installation cannot fill says why. */
@Composable
private fun TabContent(tab: Tab, state: AppState.Ready, modifier: Modifier) {
    state.areas[tab]?.message(stringResource(tab.title))?.let { TabText(it, modifier) }
}

/** [opened] is the last screen of the tab. It is another one when that is next to this one. */
@Composable
private fun ScreenContent(screen: Screen, opened: Screen?, tab: Tab, state: AppState.Ready, isCovered: Boolean) {
    val owner = LocalLifecycleOwner.current
    LaunchedEffect(screen, owner, isCovered) {
        if (!isCovered) owner.repeatOnLifecycle(Lifecycle.State.STARTED) { screen.whileShown() }
    }

    val activity = LocalActivity.current
    if (!isCovered) {
        DisposableEffect(screen) {
            // A turned phone still shows the same screen.
            onDispose { if (activity?.isChangingConfigurations != true) screen.left() }
        }
    }

    val address = state.installation.address
    var isPageMissing by rememberSaveable { mutableStateOf(false) }

    fun openPage(page: WebPath?) {
        isPageMissing = page == null || activity?.openInBrowser(page.on(address)) != true
    }

    if (isPageMissing) {
        MessageDialog(
            stringResource(R.string.page_not_opened_title),
            stringResource(R.string.page_not_opened),
            onDismiss = { isPageMissing = false },
        )
    }

    val screens = state.screens
    val describe = remember(address) { { e: ApiException -> e.message(address.displayName) } }
    val place = Place(tab, screens, state.areas, address.displayName, describe, ::openPage)
    val actions =
        CatalogActions(
            openFolder = { id, title -> screens.openFolder(tab, id, title) },
            openDashboard = { entry ->
                if (entry.opensInApp) screens.open(tab, entry) else openPage(entry.webPath)
            },
            setFavorite = { entry, isFavorite -> screens.setFavorite(entry.type, entry.id, isFavorite) },
            openHomePage = { openPage((screen as? FavoritesScreen)?.link?.page) },
        )
    when (screen) {
        is FavoritesScreen -> FavoritesContent(screen, describe, actions)

        is FolderScreen -> FolderContent(screen, describe, actions)

        is SearchScreen -> SearchContent(screen, describe, actions)

        is DashboardScreen -> DashboardContent(
            screen,
            describe,
            ::openPage,
            remember(state.areas, tab) {
                MapLinks(state.areas::canOpen) { link, title -> screens.open(tab, link, title) }
            },
        )

        is NoDashboardsScreen -> {
            val reason = screen.availability?.message(stringResource(R.string.dashboards))
            TabText(reason ?: stringResource(R.string.no_dashboards))
        }

        is ObserveScreen -> ObserveContent(place)

        is ListScreen -> ListContent(screen, place)

        is ResultScreen -> ResultContent(screen, place)

        is DeviceScreen -> DeviceContent(screen, place)

        is InterfacesScreen -> InterfacesContent(screen, place)

        is InterfaceScreen -> InterfaceContent(screen, place)

        is RecordScreen -> RecordContent(screen, place)

        is TraceScreen -> TraceContent(screen, place)

        is AlertScreen -> AlertContent(screen, place)

        is EditorScreen -> EditorContent(screen, place)

        is SavedQueriesScreen -> SavedQueriesContent(screen, place)

        is CameraListScreen -> CameraListContent(screen, place, chosen = (opened as? CameraScreen)?.camera?.id)

        is CameraScreen -> CameraContent(screen, place)
    }
}

@Composable
private fun RowScope.ScreenActions(tab: Tab, screen: Screen?, state: AppState.Ready) {
    val screens = state.screens
    // The first screen of Home, whichever that is.
    if (tab == Tab.HOME && screen == screens.paths.value[tab]?.first() && state.areas.canOpen(ExploreList.ALERTS)) {
        IconButton({ screens.openList(tab, ExploreList.ALERTS) }) {
            Icon(painterResource(R.drawable.ic_alerts), stringResource(R.string.alerts))
        }
    }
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

        else -> Unit
    }
}

@Composable
private fun FavoriteNotSaved(screens: Screens, installation: String) {
    val failure by screens.favoriteNotSaved.collectAsState()
    failure?.let {
        val title = stringResource(R.string.favorite_not_saved)
        MessageDialog(title, it.message(installation), screens::dismissFavoriteNotSaved)
    }
}

/** How an action on an alert ended that the user no longer looks at. */
@Composable
private fun AlertResult(screens: Screens, installation: String) {
    val result by screens.alertResult.collectAsState()
    val formats = rememberFormats()
    result?.let { MessageDialog(it.title, it.message(installation, formats), screens::dismissAlertResult) }
}

@Composable
private fun title(tab: Tab, screen: Screen?): String {
    val own =
        when (screen) {
            is DashboardScreen -> screen.state.collectAsState().value.title
            is FolderScreen -> screen.title
            is SearchScreen -> stringResource(R.string.search)
            is ListScreen -> screen.list.title
            is ResultScreen -> stringResource(R.string.query_result)
            is DeviceScreen -> deviceTitle(screen)
            is InterfacesScreen -> stringResource(R.string.interfaces)
            is InterfaceScreen -> screen.title
            is RecordScreen -> recordTitle(screen.list)
            is TraceScreen -> stringResource(R.string.trace)
            is AlertScreen -> stringResource(R.string.alert)
            is EditorScreen -> ObserveItem.Query.title
            is SavedQueriesScreen -> ObserveItem.SavedQueries.title
            is CameraScreen -> screen.title
            is ObserveScreen, is FavoritesScreen, is NoDashboardsScreen, is CameraListScreen, null -> ""
        }
    return own.ifEmpty { stringResource(tab.title) }
}

@Composable
private fun deviceTitle(screen: DeviceScreen): String {
    val identity by screen.identity.state.collectAsState()
    val row = (identity as? PartState.Shown)?.value
    val name = row?.let { DeviceView.of(it, rememberFormats()).title } ?: screen.title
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

private val Tab.title: Int
    get() = when (this) {
        Tab.HOME -> R.string.home
        Tab.DASHBOARDS -> R.string.dashboards
        Tab.DEVICES -> R.string.devices
        Tab.OBSERVE -> R.string.observe
        Tab.CAMERAS -> R.string.cameras
    }

private val Tab.icon: Int
    get() = when (this) {
        Tab.HOME -> R.drawable.ic_home
        Tab.DASHBOARDS -> R.drawable.ic_dashboards
        Tab.DEVICES -> R.drawable.ic_devices
        Tab.OBSERVE -> R.drawable.ic_observe
        Tab.CAMERAS -> R.drawable.ic_cameras
    }
