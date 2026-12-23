package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.appmodel.SavedQueryList
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.cameras.CameraAccess
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.DashboardEntry
import com.serviceradar.mobile.dashboards.DashboardType
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.dashboards.view.MapLink
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.ExploreQuery
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.explore.SrqlText
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.ensureActive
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
    private var home: Home,
    cameras: CameraAccess,
    private val scope: CoroutineScope,
) {
    private val api = services.dashboards
    private val current = MutableStateFlow(
        mapOf(
            Tab.HOME to listOf(first(home)),
            Tab.DASHBOARDS to listOf<Screen>(folder(null, "")),
            Tab.DEVICES to listOf<Screen>(list(ExploreList.DEVICES, ExploreQuery(ExploreList.DEVICES).text)),
            Tab.OBSERVE to listOf<Screen>(ObserveScreen()),
            Tab.CAMERAS to listOf<Screen>(CameraListScreen(services, scope.child())),
        ),
    )
    private val notSaved = MutableStateFlow<ApiException?>(null)
    private val changing = mutableSetOf<Pair<DashboardType, String>>()
    private val acting = MutableStateFlow(emptySet<String>())
    private val unseen = MutableStateFlow<AlertResult?>(null)

    /** The tabs that are built. The last screen of a path is the one to show. */
    val paths: StateFlow<Map<Tab, List<Screen>>> = current.asStateFlow()

    /** Why the last change of a favorite was not saved. */
    val favoriteNotSaved: StateFlow<ApiException?> = notSaved.asStateFlow()

    val savedQueries: SavedQueryList = services.savedQueries

    /** The IDs of the alerts that an action is changing. */
    val changingAlerts: StateFlow<Set<String>> = acting.asStateFlow()

    /** How an action ended whose alert is no longer on any screen. */
    val alertResult: StateFlow<AlertResult?> = unseen.asStateFlow()

    init {
        services.cameras.access = cameras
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
        if ((path(tab).last() as? DeviceScreen)?.uid !=
            uid
        ) {
            push(tab, DeviceScreen(uid, title, services, scope.child()))
        }
    }

    fun openInterfaces(tab: Tab, uid: String) {
        if (path(tab).last() !is InterfacesScreen) push(tab, InterfacesScreen(uid, services, scope.child()))
    }

    fun openInterface(tab: Tab, uid: String, row: SrqlRow) {
        if (path(tab).last() !is InterfaceScreen) push(tab, InterfaceScreen(uid, row, services, scope.child()))
    }

    fun openAlert(tab: Tab, id: String, title: String) {
        if ((path(tab).last() as? AlertScreen)?.id != id) push(tab, AlertScreen(id, title, services, scope.child()))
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
        if (shown?.list != list || shown.state.value.text != text) push(tab, list(list, text))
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
        val before = path.getOrNull(path.size - 2) as? ListScreen
        // A tab always starts with its own list.
        val replaces = list != null && before != null && (path.size > 2 || before.list == list)
        val answer = if (list != null) list(list, text) else ResultScreen(text, services, scope.child())
        if (replaces) keep(tab, path.size - 2, answer) else push(tab, answer)
    }

    /**
     * Sends [action] once. It goes on when the user leaves the screen. How it ended is on every screen of
     * the alert, or in [alertResult] when there is none any more.
     */
    fun changeAlert(id: String, title: String, action: AlertAction) {
        if (id in acting.value) return
        acting.update { it + id }
        alertScreens(id).forEach { it.show(null) }
        scope.launch {
            val answer = attempt { services.alerts.change(id, action) }
            // The answer can arrive although the user has signed out.
            ensureActive()
            answer.onSuccess { change -> current.value.values.flatten().forEach { it.alertChanged(change.alert) } }
            val result = AlertResult(title, action, answer, services.clock.instant())
            val shown = alertScreens(id)
            shown.forEach { it.show(result) }
            if (shown.isEmpty()) unseen.value = result
            acting.update { it - id }
        }
    }

    fun dismissAlertResult() {
        unseen.value = null
    }

    private fun alertScreens(id: String) =
        current.value.values.flatten().filterIsInstance<AlertScreen>().filter { it.id == id }

    // Folders and favorites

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
    internal fun show(next: Home, cameras: CameraAccess) {
        services.cameras.access = cameras
        if (next == home) return
        home = next
        path(Tab.HOME).forEach { it.close() }
        current.update { it + (Tab.HOME to listOf(first(next))) }
    }

    internal fun close() {
        current.value.values.flatten().forEach { it.close() }
        scope.cancel()
    }

    private fun first(home: Home): Screen = when (home) {
        is Home.Dashboard -> dashboard(DashboardType.AUTHORED, home.id, home.title, null, Feature.HOME_DASHBOARD)

        // Only the server knows whether the app can show it.
        is Home.Package ->
            dashboard(DashboardType.PACKAGE, home.id, home.link.title, null, Feature.HOME_DASHBOARD) {
                replaceHome(favorites(home.link))
            }

        is Home.Favorites -> favorites(home.link)

        is Home.NoDashboards -> NoDashboardsScreen(home.availability)
    }

    private fun replaceHome(first: Screen) {
        path(Tab.HOME).first().close()
        current.update { it + (Tab.HOME to listOf(first) + it.getValue(Tab.HOME).drop(1)) }
    }

    private fun favorites(link: Home.Link?) = FavoritesScreen(link, folder(null, ""))

    private fun folder(id: String?, title: String) = FolderScreen(id, title, api, scope.child())

    private fun dashboard(
        type: DashboardType,
        id: String,
        title: String,
        folderId: String?,
        feature: Feature,
        onMissing: () -> Unit = {},
    ) = DashboardScreen(type, id, title, folderId, feature, api, scope.child(), services.clock, onMissing)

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
