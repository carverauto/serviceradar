package com.serviceradar.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Box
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
import androidx.compose.material3.Scaffold
import androidx.compose.material3.ScaffoldDefaults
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
import com.serviceradar.mobile.appmodel.screens.HomeScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.dashboards.view.showsGrid
import com.serviceradar.mobile.platform.LocalPictureInPicture
import com.serviceradar.mobile.state.AlertDialogs
import com.serviceradar.mobile.state.RedBar
import com.serviceradar.mobile.state.UndoAcknowledge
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
    val back = { screens.back(tab) }.takeIf { path.size > 1 }
    val account = @Composable { AccountMenu(state, onOpen, onAdd) }
    val (monitor, now) = rememberMonitor(screens)
    // On a phone on its side, a camera gets the place of the tabs too.
    val isLow = LocalConfiguration.current.screenHeightDp < LOW_SCREEN_DP
    val hasTabs = !isSmall && !(isLow && screen is CameraScreen)
    val isWide = isWide()

    val openInstallations = { onOpen(Feature.MANAGE_INSTALLATIONS) }
    val frame = Frame(state, tab, isCovered, now, { chosen = it }, openInstallations, account)

    WhileStarted(screens, tab, isCovered) { if (!isCovered) screens.monitor.watch(tab) }
    BackHandler(enabled = back != null) { back?.invoke() }
    FavoriteNotSaved(screens, name)
    AlertDialogs(screens, name)
    // Fields and charts run below a camera hole at the side, words do not.
    val isWhole = screen?.hasOwnTop == true && shown.size == 1
    val side = LocalPageSide.current
    val inset = side + sideInset(hasRail = hasTabs && isWide)
    Row {
        if (hasTabs && isWide) TabRail(state.areas.tabs, tab, monitor.badge(now)) { chosen = it }
        Scaffold(
            Modifier.weight(1f),
            topBar = {
                if (!isSmall && screen?.hasOwnTop != true) ScreenTop(tab, screen, screens, back, account)
            },
            bottomBar = {
                if (!hasTabs) return@Scaffold
                Column {
                    CompositionLocalProvider(LocalPageSide provides inset) {
                        RedBar(monitor.redBar(now), tab, screen, screens, isLast = isWide)
                    }
                    // The page of an alert has its own bar there.
                    if (!isWide && screen !is AlertScreen) {
                        TabBar(state.areas.tabs, tab, monitor.badge(now)) { chosen = it }
                    }
                }
            },
            snackbarHost = { UndoAcknowledge(screens) },
            containerColor = LocalPalette.current.canvas,
            contentWindowInsets = when {
                isWhole -> WindowInsets()
                screen?.hasOwnTop != true -> ScaffoldDefaults.contentWindowInsets
                else -> ScaffoldDefaults.contentWindowInsets.only(WindowInsetsSides.Horizontal)
            },
        ) { padding ->
            val modifier = Modifier.padding(padding).consumeWindowInsets(padding)
            if (screen == null) TabContent(tab, state, modifier)
            Row(modifier) {
                for (each in shown) {
                    key(each.key) {
                        val bottom = if (each is AlertScreen) Modifier else Modifier.navigationBarsPadding()
                        Box(bottom.weight(if (each == screen) PAGE_WIDTH else LIST_WIDTH)) {
                            // The place in a list stays while the user is on a screen after it.
                            saved.SaveableStateProvider(each.key) {
                                CompositionLocalProvider(LocalPageSide provides if (isWhole) inset else side) {
                                    ScreenContent(each, opened = screen, frame)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/** What the bars and a camera hole take of the sides. The rail keeps free of its own side. */
@Composable
private fun sideInset(hasRail: Boolean): Dp {
    val insets = WindowInsets.safeDrawing.asPaddingValues()
    val direction = LocalLayoutDirection.current
    val end = insets.calculateEndPadding(direction)
    return if (hasRail) end else maxOf(insets.calculateStartPadding(direction), end)
}

private const val LOW_SCREEN_DP = 480

/** The parts of the width that a page and its list get next to each other. */
private const val PAGE_WIDTH = 3f
private const val LIST_WIDTH = 2f

/** The screens at the end of [path] that are seen at once. A tablet shows a camera or an alert next to its list. */
@Composable
private fun shownTogether(path: List<Screen>): List<Screen> {
    val narrow = LocalConfiguration.current.smallestScreenWidthDp
    val last = path.takeLast(2)
    val (list, page) = last.first() to last.last()
    val hasRoom = when {
        list is CameraListScreen && page is CameraScreen ->
            showsGrid(narrow.toFloat(), LocalDensity.current.fontScale)

        (list is HomeScreen || list is AlertsScreen) && page is AlertScreen -> isWide()

        else -> false
    }
    return if (hasRoom) last else path.takeLast(1)
}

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
