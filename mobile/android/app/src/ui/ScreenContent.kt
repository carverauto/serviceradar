package com.serviceradar.mobile.ui

import androidx.activity.compose.LocalActivity
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.appmodel.screens.AlertsScreen
import com.serviceradar.mobile.appmodel.screens.CameraListScreen
import com.serviceradar.mobile.appmodel.screens.CameraScreen
import com.serviceradar.mobile.appmodel.screens.DashboardScreen
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.appmodel.screens.DevicesScreen
import com.serviceradar.mobile.appmodel.screens.EditorScreen
import com.serviceradar.mobile.appmodel.screens.ExploreScreen
import com.serviceradar.mobile.appmodel.screens.FolderScreen
import com.serviceradar.mobile.appmodel.screens.HomeScreen
import com.serviceradar.mobile.appmodel.screens.InterfaceScreen
import com.serviceradar.mobile.appmodel.screens.ListScreen
import com.serviceradar.mobile.appmodel.screens.PortsScreen
import com.serviceradar.mobile.appmodel.screens.RecordScreen
import com.serviceradar.mobile.appmodel.screens.ResultScreen
import com.serviceradar.mobile.appmodel.screens.SavedQueriesScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.appmodel.screens.SearchScreen
import com.serviceradar.mobile.appmodel.screens.TraceScreen
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.observe.DeviceContent
import com.serviceradar.mobile.observe.DevicesContent
import com.serviceradar.mobile.observe.EditorContent
import com.serviceradar.mobile.observe.ExploreContent
import com.serviceradar.mobile.observe.InterfaceContent
import com.serviceradar.mobile.observe.ListContent
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.observe.PortsContent
import com.serviceradar.mobile.observe.RecordContent
import com.serviceradar.mobile.observe.ResultContent
import com.serviceradar.mobile.observe.SavedQueriesContent
import com.serviceradar.mobile.observe.TraceContent
import com.serviceradar.mobile.panels.DashboardContent
import com.serviceradar.mobile.panels.MapLinks
import com.serviceradar.mobile.platform.openInBrowser
import com.serviceradar.mobile.state.AlertContent
import com.serviceradar.mobile.state.AlertsContent
import com.serviceradar.mobile.state.HomeContent
import com.serviceradar.mobile.tabs.CatalogActions
import com.serviceradar.mobile.tabs.FolderContent
import com.serviceradar.mobile.tabs.SearchContent
import com.serviceradar.mobile.video.CameraContent
import com.serviceradar.mobile.video.CameraListContent
import java.time.Instant

/** What the tabs around a page give it. */
class Frame(
    val state: AppState.Ready,
    val tab: Tab,
    /** Another screen is over it. */
    val isCovered: Boolean,
    val now: Instant,
    /** Goes to another tab. */
    val select: (Tab) -> Unit,
    /** Opens the list of installations. */
    val openInstallations: () -> Unit,
    /** The button of the account. */
    val account: @Composable () -> Unit,
    /** Null on the first page of a tab, and next to its list. */
    val onBack: (() -> Unit)?,
    /** There is room for a page next to the list that the tab begins with. */
    val hasPlaceBeside: Boolean,
)

/** [opened] is the screen that the user opened from this one. Null when this is the last one. */
@Composable
fun ScreenContent(screen: Screen, opened: Screen?, frame: Frame) {
    WhileStarted(screen, frame.isCovered) { if (!frame.isCovered) screen.whileShown() }

    val activity = LocalActivity.current
    if (!frame.isCovered) {
        DisposableEffect(screen) {
            // A turned phone still shows the same screen.
            onDispose { if (activity?.isChangingConfigurations != true) screen.left() }
        }
    }

    val state = frame.state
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

    val (tab, screens) = frame.tab to state.screens
    val describe = remember(address, screen) {
        { e: ApiException ->
            when (screen) {
                is ListScreen -> e.message(address.displayName, screen.filter.state.value.text)
                is ResultScreen -> e.message(address.displayName, screen.text)
                else -> e.message(address.displayName)
            }
        }
    }
    val place = Place(tab, screens, state.areas, address.displayName, describe, ::openPage)
    val actions = CatalogActions(
        openFolder = { id, title -> screens.openFolder(tab, id, title) },
        openDashboard = { entry -> if (entry.opensInApp) screens.open(tab, entry) else openPage(entry.webPath) },
        setFavorite = { entry, isFavorite -> screens.setFavorite(entry.type, entry.id, isFavorite) },
    )
    when (screen) {
        is HomeScreen -> HomeContent(screen, place, frame, opened)

        is AlertsScreen -> AlertsContent(screen, place, frame, opened)

        is AlertScreen -> AlertContent(screen, place, frame)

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

        is ExploreScreen -> ExploreContent(screen, place, actions)

        is DevicesScreen -> DevicesContent(screen, place, frame, opened)

        is ListScreen -> ListContent(screen, place)

        is ResultScreen -> ResultContent(screen, place)

        is DeviceScreen -> DeviceContent(screen, place, frame)

        is PortsScreen -> PortsContent(screen, place, frame)

        is InterfaceScreen -> InterfaceContent(screen, place, frame)

        is RecordScreen -> RecordContent(screen, place)

        is TraceScreen -> TraceContent(screen, place)

        is EditorScreen -> EditorContent(screen, place)

        is SavedQueriesScreen -> SavedQueriesContent(screen, place)

        is CameraListScreen -> CameraListContent(screen, place, frame, opened)

        is CameraScreen -> CameraContent(screen, place, frame)
    }
}
