package com.serviceradar.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.layout.RowScope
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
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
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
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.screens.DashboardScreen
import com.serviceradar.mobile.appmodel.screens.FavoritesScreen
import com.serviceradar.mobile.appmodel.screens.FolderScreen
import com.serviceradar.mobile.appmodel.screens.NoDashboardsScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.appmodel.screens.SearchScreen
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.view.MapLink
import com.serviceradar.mobile.panels.DashboardContent
import com.serviceradar.mobile.platform.openInBrowser
import com.serviceradar.mobile.tabs.CatalogActions
import com.serviceradar.mobile.tabs.FavoriteButton
import com.serviceradar.mobile.tabs.FavoritesContent
import com.serviceradar.mobile.tabs.FolderContent
import com.serviceradar.mobile.tabs.ObserveTab
import com.serviceradar.mobile.tabs.SearchContent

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
    val screen = path.lastOrNull()
    val back = { screens.back(tab) }.takeIf { path.size > 1 }

    BackHandler(enabled = back != null) { back?.invoke() }
    FavoriteNotSaved(screens, state.installation.displayName)
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(title(tab, screen)) },
                navigationIcon = {
                    back?.let {
                        IconButton(it) { Icon(painterResource(R.drawable.ic_back), stringResource(R.string.back)) }
                    }
                },
                actions = {
                    ScreenActions(tab, screen, screens)
                    if (back == null) AccountMenu(state, onOpen, onAdd)
                },
            )
        },
        bottomBar = {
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
        val modifier = Modifier.padding(padding)
        if (screen == null) {
            TabContent(tab, state, modifier)
        } else {
            // The place in a list stays while the user is on a screen after it.
            saved.SaveableStateProvider(screen.key) { ScreenContent(screen, tab, state, isCovered, modifier) }
        }
    }
}

/** Five names fit side by side only in their usual size. iOS does not enlarge them either. */
@Composable
private fun TabLabel(name: String) {
    val density = LocalDensity.current
    CompositionLocalProvider(LocalDensity provides Density(density.density, minOf(density.fontScale, 1f))) {
        Text(name, maxLines = 1)
    }
}

/** A tab without screens says why. */
@Composable
private fun TabContent(tab: Tab, state: AppState.Ready, modifier: Modifier) {
    val availability = state.areas[tab] ?: return
    when {
        availability != Availability.AVAILABLE -> TabText(unavailableText(tab.title, availability), modifier)
        tab == Tab.OBSERVE -> ObserveTab(state, modifier)
        else -> TabText(stringResource(R.string.not_built_yet), modifier)
    }
}

@Composable
private fun ScreenContent(screen: Screen, tab: Tab, state: AppState.Ready, isCovered: Boolean, modifier: Modifier) {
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
    var isPageMissing by remember { mutableStateOf(false) }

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
        is FavoritesScreen -> FavoritesContent(screen, describe, actions, modifier)

        is FolderScreen -> FolderContent(screen, describe, actions, modifier)

        is SearchScreen -> SearchContent(screen, describe, actions, modifier)

        is DashboardScreen -> DashboardContent(
            screen,
            describe,
            ::openPage,
            onOpenLink = { link, title ->
                when (link) {
                    is MapLink.OfDashboard -> screens.openDashboard(tab, link.type, link.id, title)
                    is MapLink.Page -> openPage(link.path)
                }
            },
            modifier,
        )

        is NoDashboardsScreen -> {
            val reason = screen.availability
            val text =
                if (reason == null) {
                    stringResource(R.string.no_dashboards)
                } else {
                    unavailableText(R.string.dashboards, reason)
                }
            TabText(text, modifier)
        }
    }
}

@Composable
private fun RowScope.ScreenActions(tab: Tab, screen: Screen?, screens: Screens) {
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

@Composable
private fun title(tab: Tab, screen: Screen?): String {
    val own =
        when (screen) {
            is DashboardScreen -> screen.state.collectAsState().value.title
            is FolderScreen -> screen.title
            is SearchScreen -> stringResource(R.string.search)
            else -> ""
        }
    return own.ifEmpty { stringResource(tab.title) }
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
