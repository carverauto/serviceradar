package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Areas
import com.serviceradar.mobile.appmodel.Availability
import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.appmodel.SavedQueryList
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.DashboardEntry
import com.serviceradar.mobile.dashboards.DashboardType
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.MapLink
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.ExploreQuery
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.explore.SrqlText
import com.serviceradar.mobile.explore.device.PortChoice
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.job
import kotlinx.coroutines.launch

/**
 * The screens of the installation the user is signed in to. Each tab has a path from its first
 * screen to the one it shows, and keeps it while the user is on another tab.
 *
 * Call it only from the thread that [scope] runs on, which ends with the screens.
 */
class Screens internal constructor(
    private val services: Services,
    private var home: HomeDashboard?,
    areas: Areas,
    private val scope: CoroutineScope,
    /** For what goes on after the screens. */
    sending: CoroutineScope,
) {
    private val api = services.dashboards
    private val current = MutableStateFlow(
        mapOf(
            Tab.HOME to listOf<Screen>(home(areas)),
            Tab.ALERTS to listOf<Screen>(AlertsScreen(services, scope.child())),
            Tab.DEVICES to listOf<Screen>(DevicesScreen(services, scope.child())),
            Tab.CAMERAS to listOf<Screen>(CameraListScreen(services, scope.child())),
            Tab.EXPLORE to listOf<Screen>(explore(home, areas)),
        ),
    )
    private val notSaved = MutableStateFlow<ApiException?>(null)
    private val changing = mutableSetOf<Pair<DashboardType, String>>()
    private var showsCameras = showsCameras(areas)
    private var hasDashboards = areas.hasDashboards
    private var devices = areas.devices

    /** The tabs that are built. The last screen of a path is the one to show. */
    val paths: StateFlow<Map<Tab, List<Screen>>> = current.asStateFlow()

    /** Why the last change of a favorite was not saved. */
    val favoriteNotSaved: StateFlow<ApiException?> = notSaved.asStateFlow()

    val savedQueries: SavedQueryList = services.savedQueries

    /** The state of the installation, which more than one tab shows. */
    val monitor = StateMonitor(services, scope, areas.state)

    val alerts = AlertChanges(services, monitor, scope, sending) { current.value.values.flatten() }

    init {
        services.cameras.access = areas.cameras
    }

    /** Opens a dashboard. One that runs only in the browser has no screen. */
    fun open(tab: Tab, entry: DashboardEntry) {
        if (entry.opensInApp) open(tab, entry.type, entry.id, entry.title, entry.folderId)
    }

    private fun openDashboard(tab: Tab, type: DashboardType, id: String, title: String) =
        open(tab, type, id, title, null)

    private fun open(tab: Tab, type: DashboardType, id: String, title: String, folderId: String?) {
        val shown = path(tab).last() as? DashboardScreen
        // A second tap.
        if (shown?.type == type && shown.id == id && shown.folderId == folderId) return
        push(tab, dashboard(type, id, title, folderId, Feature.DASHBOARD_VIEW))
    }

    // Devices, observability and alerts

    fun openDevice(tab: Tab, uid: String, title: String) {
        if ((path(tab).last() as? DeviceScreen)?.uid == uid) return
        push(tab, DeviceScreen(uid, title, devices, services, scope.child()))
    }

    /** The list of the ports of the [device] that is open. It opens on the [choice]. */
    fun openPorts(tab: Tab, device: DeviceScreen, choice: PortChoice) {
        if (path(tab).last() == device) push(tab, PortsScreen(device, choice, services, scope.child()))
    }

    /** A port of the [device], as its [row] in the list says. */
    fun openInterface(tab: Tab, device: DeviceScreen, row: SrqlRow) {
        if (path(tab).last() is InterfaceScreen) return
        val isOffline = device.page.value.isOffline
        push(tab, InterfaceScreen(device.uid, row, isOffline, devices.hasMetrics, services, scope.child()))
    }

    fun openAlert(tab: Tab, id: String, title: String) {
        if ((path(tab).last() as? AlertScreen)?.id == id) return
        val state = monitor.state.value
        val known = (state.open?.alerts.orEmpty() + state.home?.lastAlerts.orEmpty()).find { it.id == id }
        push(tab, AlertScreen(id, title, known, services, scope.child()))
    }

    /** [summary] is the row of the trace, when the user came from one. */
    fun openTrace(tab: Tab, id: String, summary: SrqlRow? = null) {
        if ((path(tab).last() as? TraceScreen)?.id != id) push(tab, TraceScreen(id, summary, services, scope.child()))
    }

    /** Opens a camera of the list, or of a device. */
    fun openCamera(tab: Tab, camera: Camera) {
        if ((path(tab).last() as? CameraScreen)?.camera?.id != camera.id) {
            push(tab, CameraScreen(camera, services.cameras, scope.child()))
        }
    }

    /** Shows the rows of the query [text], or of the list as it is without a filter. */
    fun openList(tab: Tab, list: ExploreList, text: String = ExploreQuery(list).text) {
        val shown = path(tab).last() as? ListScreen
        if (shown?.list != list || shown.filter.state.value.text != text) push(tab, list(list, text))
    }

    /** Opens what [row] is about. */
    fun openRow(tab: Tab, list: ExploreList, row: ExploreRow) {
        val key = row.key
        when (list) {
            ExploreList.DEVICES -> if (key != null) openDevice(tab, key, row.row.title)

            ExploreList.ALERTS -> if (key != null) openAlert(tab, key, row.row.title)

            ExploreList.TRACES -> if (key != null) openTrace(tab, key, row.source)

            ExploreList.LOGS, ExploreList.EVENTS, ExploreList.METRICS, ExploreList.FLOWS ->
                if (path(tab).last() !is RecordScreen) push(tab, RecordScreen(list, row.source))
        }
    }

    /** Goes back to the editor that the shown screen came from, when it still has the same [text]. */
    fun openEditor(tab: Tab, text: String = EditorScreen.START) {
        val path = path(tab)
        when {
            (path.last() as? EditorScreen)?.state?.value?.text == text -> Unit
            (path.getOrNull(path.size - 2) as? EditorScreen)?.state?.value?.text == text -> back(tab)
            else -> push(tab, EditorScreen(text, services))
        }
    }

    fun openSavedQueries(tab: Tab) {
        if (path(tab).last() !is SavedQueriesScreen) push(tab, SavedQueriesScreen(services.savedQueries))
    }

    /** Shows the rows of the query [text], or the editor when that is not a query yet. */
    fun openQuery(tab: Tab, text: String) {
        val list = ExploreList.of(text)
        when {
            list != null -> openList(tab, list, text)
            SrqlText.entity(text) == null -> openEditor(tab, text)
            (path(tab).last() as? ResultScreen)?.text != text -> push(tab, ResultScreen(text, services, scope.child()))
        }
    }

    /** Opens what a row of a map leads to. The [title] is what to show until it is here. */
    fun open(tab: Tab, link: MapLink, title: String) = when (link) {
        is MapLink.OfDashboard -> openDashboard(tab, link.type, link.id, title)
        is MapLink.Device -> openDevice(tab, link.uid, title)
        is MapLink.Alert -> openAlert(tab, link.id, title)
    }

    /** Runs the text of the editor that [tab] shows. The answer takes the place of the list it was opened from. */
    fun run(tab: Tab) {
        val path = path(tab)
        val editor = path.last() as? EditorScreen ?: return
        if (!editor.canRun()) return
        val text = editor.state.value.text
        val list = ExploreList.of(text)
        if (list == null) return push(tab, ResultScreen(text, services, scope.child()))
        val kept = when (path.getOrNull(path.size - 2)) {
            is ListScreen -> path.size - 2

            // A tab always starts with its own screen.
            is DevicesScreen -> path.size - 1

            else -> path.size
        }
        keep(tab, kept, list(list, text))
    }

    // Folders and favorites

    /** Opens the dashboard that the user chose as home. */
    fun openHomeDashboard(tab: Tab, chosen: HomeDashboard) {
        val shown = path(tab).last() as? DashboardScreen
        if (shown?.type == chosen.type && shown.id == chosen.id) return
        push(tab, dashboard(chosen.type, chosen.id, chosen.title, null, Feature.HOME_DASHBOARD))
    }

    /** Goes to a folder, back to it when the user came from there. A null [id] is the root. */
    fun openFolder(tab: Tab, id: String?, title: String) {
        val place = path(tab).indexOfLast { it is FolderScreen && it.id == id }
        if (place < 0) push(tab, folder(id, title)) else keep(tab, place + 1)
    }

    fun openSearch(tab: Tab) {
        if (path(tab).last() !is SearchScreen) push(tab, SearchScreen(api, scope.child()))
    }

    /** Does nothing on the first screen of [tab]. */
    fun back(tab: Tab) = keep(tab, (path(tab).size - 1).coerceAtLeast(1))

    /** Leaves all that came after [screen]. */
    fun backTo(tab: Tab, screen: Screen) {
        val index = path(tab).indexOf(screen)
        if (index in 0 until path(tab).lastIndex) keep(tab, index + 1)
    }

    /** Does nothing while the last change of the same dashboard is on its way. */
    fun setFavorite(type: DashboardType, id: String, isFavorite: Boolean) {
        if (!changing.add(type to id)) return
        notSaved.value = null
        scope.launch {
            try {
                val saved = api.setFavorite(type, id, isFavorite)
                current.value.values.flatten().forEach { it.favoriteChanged(type, id, saved) }
            } catch (e: ApiException) {
                notSaved.value = e
            } finally {
                changing -= type to id
            }
        }
    }

    fun dismissFavoriteNotSaved() {
        notSaved.value = null
    }

    /** The user's home and permissions may have changed since the app asked last. */
    internal fun show(next: HomeDashboard?, areas: Areas) {
        services.cameras.access = areas.cameras
        devices = areas.devices
        monitor.allow(areas.state)
        if (showsCameras(areas) != showsCameras) {
            showsCameras = !showsCameras
            startWith(Tab.HOME, home(areas))
        }
        if (next != home || areas.hasDashboards != hasDashboards) {
            home = next
            hasDashboards = areas.hasDashboards
            startWith(Tab.EXPLORE, explore(next, areas))
        }
    }

    /** What the user opened from the first screen stays. */
    private fun startWith(tab: Tab, first: Screen) {
        path(tab).first().close()
        current.update { it + (tab to listOf(first) + path(tab).drop(1)) }
    }

    internal fun close() {
        current.value.values.flatten().forEach { it.close() }
        scope.cancel()
    }

    private fun home(areas: Areas) =
        HomeScreen(if (showsCameras(areas)) CameraListScreen(services, scope.child(), isHome = true) else null)

    private fun explore(home: HomeDashboard?, areas: Areas) =
        if (areas.hasDashboards) ExploreScreen(home, folder(null, "")) else ExploreScreen(null, null)

    private val Areas.devices: DeviceAccess
        get() = DeviceAccess(canOpen(ExploreList.ALERTS), canOpen(ExploreList.LOGS), canOpen(ExploreList.METRICS))

    private val Areas.hasDashboards: Boolean
        get() = dashboards == Availability.AVAILABLE

    /** Then Home has nothing to say about the state. */
    private fun showsCameras(areas: Areas) = !areas.state.hasDevices && !areas.state.hasAlerts && areas.canOpenCameras

    private fun folder(id: String?, title: String) = FolderScreen(id, title, api, scope.child())

    private fun dashboard(type: DashboardType, id: String, title: String, folderId: String?, feature: Feature) =
        DashboardScreen(type, id, title, folderId, feature, api, scope.child(), services.clock)

    private fun list(list: ExploreList, text: String) = ListScreen(list, text, services, scope.child())

    private fun path(tab: Tab): List<Screen> = current.value.getValue(tab)

    private fun push(tab: Tab, screen: Screen) = current.update { it + (tab to it.getValue(tab) + screen) }

    /** Leaves the first [count] screens of the path, with [next] after them. */
    private fun keep(tab: Tab, count: Int, vararg next: Screen) {
        val path = path(tab)
        path.drop(count).forEach { it.close() }
        current.update { it + (tab to path.take(count) + next) }
    }
}

internal fun CoroutineScope.child() = CoroutineScope(coroutineContext + SupervisorJob(coroutineContext.job))
