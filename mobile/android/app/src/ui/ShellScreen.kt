package com.serviceradar.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.calculateEndPadding
import androidx.compose.foundation.layout.calculateStartPadding
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Scaffold
import androidx.compose.material3.ScaffoldDefaults
import androidx.compose.material3.VerticalDivider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.Dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.Availability
import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.appmodel.screens.AlertsScreen
import com.serviceradar.mobile.appmodel.screens.CameraListScreen
import com.serviceradar.mobile.appmodel.screens.CameraScreen
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.appmodel.screens.DevicesScreen
import com.serviceradar.mobile.appmodel.screens.HomeScreen
import com.serviceradar.mobile.appmodel.screens.InterfaceScreen
import com.serviceradar.mobile.appmodel.screens.PortsScreen
import com.serviceradar.mobile.appmodel.screens.RecordScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.dashboards.view.showsGrid
import com.serviceradar.mobile.platform.LocalPictureInPicture
import com.serviceradar.mobile.state.AlertDialogs
import com.serviceradar.mobile.state.RedBar
import com.serviceradar.mobile.state.UndoAcknowledge
import com.serviceradar.mobile.state.redBand
import com.serviceradar.mobile.state.rememberMonitor

/**
 * The tabs of the installation the user is signed in to. While it [isCovered] by another screen,
 * nothing loads.
 */
@Composable
fun ShellScreen(state: AppState.Ready, isCovered: Boolean, onOpen: (Feature) -> Unit, onAdd: () -> Unit) {
    val screens = state.screens
    val name = state.installation.displayName
    val paths by screens.paths.collectAsState()
    val saved = rememberSaveableStateHolder()
    var chosen by rememberSaveable { mutableStateOf(Tab.HOME) }
    // A refresh can take the permission for the chosen tab away.
    val tab = chosen.takeIf { it in state.areas.tabs } ?: Tab.HOME
    val path = paths[tab].orEmpty().takeIf { state.areas[tab] == Availability.AVAILABLE }.orEmpty()
    val screen = path.lastOrNull()
    // Then there is room for the picture alone.
    val isSmall = LocalPictureInPicture.current.isActive
    val shown = if (isSmall) path.takeLast(1) else shownTogether(path)
    // Next to its list the first page has no way back: another one would open at once.
    val isBeside = shown.size == 2 && path.size == 2 && screen?.opensBeside(path.first()) == true
    val back = { screens.back(tab) }.takeIf { path.size > 1 && !isBeside }
    val account = @Composable { AccountMenu(state, onOpen, onAdd) }
    val (monitor, now) = rememberMonitor(screens)
    val isWide = isWide()
    // The bar of the recordings has the place of the tabs, and on a phone on its side the picture has all of it.
    val isCameraAlone = screen is CameraScreen && isLowScreen()
    val hasRail = !isSmall && isWide && !isCameraAlone
    val answered = answeredOn(screen, state.areas.canChangeAlerts)
    // A page with answers has its own bar there. Next to its list a camera opens by itself, so the tabs stay.
    val hasTabBar = !isSmall && !isWide && answered == null && (screen !is CameraScreen || shown.size == 2)
    val redBand = redBand(monitor, now, tab, screens).takeIf { !isSmall && !isCameraAlone }

    val openInstallations = { onOpen(Feature.MANAGE_INSTALLATIONS) }
    val hasPlaceBeside = !isSmall && path.firstOrNull()?.let { hasPlaceBeside(it) } == true
    val frame = Frame(state, tab, isCovered, now, { chosen = it }, openInstallations, account, back, hasPlaceBeside)
    WhileStarted(screens, tab, isCovered) { if (!isCovered) screens.monitor.watch(tab) }
    BackHandler(enabled = back != null) { back?.invoke() }
    FavoriteNotSaved(screens, name)
    AlertDialogs(screens, name)
    // Fields and charts run below a camera hole at the side, words do not.
    val isWhole = screen != null && shown.all { it.hasOwnTop }
    val side = LocalPageSide.current
    val inset = side + sideInset(hasRail)
    Row {
        if (hasRail) TabRail(state.areas.tabs, tab, monitor.badge(now)) { chosen = it }
        Scaffold(
            Modifier.weight(1f),
            bottomBar = {
                Column {
                    if (redBand != null && shown.size < 2 && answered == null) {
                        CompositionLocalProvider(LocalPageSide provides inset) {
                            RedBar(redBand, tab, screens, isLast = !hasTabBar)
                        }
                    }
                    if (hasTabBar) TabBar(state.areas.tabs, tab, monitor.badge(now)) { chosen = it }
                }
            },
            snackbarHost = { UndoAcknowledge(screens) },
            containerColor = LocalPalette.current.canvas,
            contentWindowInsets =
                if (isWhole) {
                    WindowInsets()
                } else {
                    ScaffoldDefaults.contentWindowInsets.only(
                        WindowInsetsSides.Horizontal,
                    )
                },
        ) { padding ->
            val modifier = Modifier.padding(padding).consumeWindowInsets(padding)
            if (screen == null) {
                Column(modifier) {
                    ScreenTop(tab, screen = null, screens, onBack = null, account)
                    TabContent(tab, state, Modifier)
                }
            }
            Row(modifier) {
                for (each in shown) {
                    if (each != shown.first()) VerticalDivider(color = LocalPalette.current.line)
                    key(each.key) {
                        val isList = shown.size == 2 && each != screen
                        // The page next to the list may have its answers already.
                        val band = redBand?.takeIf { isList && it.alert.id != answered }
                        Column(Modifier.weight(if (shown.size == 1 || isList) LIST_WIDTH else PAGE_WIDTH)) {
                            // These have a bar of their own that goes down to the edge.
                            val hasBar =
                                band != null || (each == screen && (answered != null || screen is CameraScreen))
                            Column(
                                Modifier.weight(1f).then(if (hasBar) Modifier else Modifier.navigationBarsPadding()),
                            ) {
                                if (!isSmall && !each.hasOwnTop) {
                                    ScreenTop(
                                        tab,
                                        each,
                                        screens,
                                        back.takeIf { each == screen },
                                        account.takeIf { shown.size == 1 || isList },
                                    )
                                }
                                // The place in a list stays while the user is on a screen after it.
                                saved.SaveableStateProvider(each.key) {
                                    CompositionLocalProvider(
                                        LocalPageSide provides if (isWhole && !isList) inset else side,
                                    ) {
                                        ScreenContent(each, opened = path.getOrNull(path.indexOf(each) + 1), frame)
                                    }
                                }
                            }
                            band?.let { RedBar(it, tab, screens, isLast = !hasTabBar) }
                        }
                    }
                }
            }
        }
    }
}

/** The alert whose answers stand at the bottom of the [screen], where the tabs are otherwise. */
@Composable
private fun answeredOn(screen: Screen?, canChangeAlerts: Boolean): String? = when (screen) {
    is AlertScreen -> screen.id
    is DeviceScreen -> screen.page.collectAsState().value.alertToAnswer()?.id?.takeIf { canChangeAlerts }
    else -> null
}

/** What the bars and a camera hole take of the sides. The rail keeps free of its own side. */
@Composable
private fun sideInset(hasRail: Boolean): Dp {
    val insets = WindowInsets.safeDrawing.asPaddingValues()
    val direction = LocalLayoutDirection.current
    val end = insets.calculateEndPadding(direction)
    return if (hasRail) end else maxOf(insets.calculateStartPadding(direction), end)
}

/** The parts of the width that a page and its list get next to each other. */
private const val PAGE_WIDTH = 3f
private const val LIST_WIDTH = 2f

/** Whether there is room for a page next to this [list]. */
@Composable
private fun hasPlaceBeside(list: Screen): Boolean = when (list) {
    is CameraListScreen ->
        showsGrid(LocalConfiguration.current.smallestScreenWidthDp.toFloat(), LocalDensity.current.fontScale)

    is HomeScreen, is AlertsScreen, is DevicesScreen -> isWide()

    else -> false
}

/** Whether this page opens by itself next to [list]. */
private fun Screen.opensBeside(list: Screen): Boolean = when (list) {
    is AlertsScreen -> this is AlertScreen
    is DevicesScreen -> this is DeviceScreen
    is CameraListScreen -> this is CameraScreen
    else -> false
}

/** The screens of [path] that are seen at once: the last one, and its list where there is room for both. */
@Composable
private fun shownTogether(path: List<Screen>): List<Screen> {
    val list = path.firstOrNull() ?: return path
    val isPage = path.size > 1 && path.drop(1).all { it.isPageOfList }
    return if (isPage && hasPlaceBeside(list)) listOf(list, path.last()) else path.takeLast(1)
}

/** One thing, and no list that needs the whole width. */
private val Screen.isPageOfList: Boolean
    get() = this is AlertScreen || this is DeviceScreen || this is PortsScreen || this is InterfaceScreen ||
        this is CameraScreen || this is RecordScreen

/** A tab that the installation cannot fill says why. */
@Composable
private fun TabContent(tab: Tab, state: AppState.Ready, modifier: Modifier) {
    state.areas[tab]?.message(stringResource(tab.title))?.let { TabText(it, modifier) }
}

@Composable
private fun FavoriteNotSaved(screens: Screens, installation: String) {
    val failure by screens.favoriteNotSaved.collectAsState()
    failure?.let {
        val title = stringResource(R.string.favorite_not_saved)
        MessageDialog(title, it.message(installation), screens::dismissFavoriteNotSaved)
    }
}
