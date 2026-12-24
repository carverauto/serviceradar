package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.DashboardEntry
import com.serviceradar.mobile.dashboards.DashboardType
import com.serviceradar.mobile.dashboards.view.MapLink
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
    private var home: Home,
    private val scope: CoroutineScope,
) {
    private val api = services.dashboards
    private val current = MutableStateFlow(
        mapOf(
            Tab.HOME to listOf(first(home)),
            Tab.DASHBOARDS to listOf<Screen>(folder(null, "")),
        ),
    )
    private val notSaved = MutableStateFlow<ApiException?>(null)
    private val changing = mutableSetOf<Pair<DashboardType, String>>()

    /** The tabs that are built. The last screen of a path is the one to show. */
    val paths: StateFlow<Map<Tab, List<Screen>>> = current.asStateFlow()

    /** Why the last change of a favorite was not saved. */
    val favoriteNotSaved: StateFlow<ApiException?> = notSaved.asStateFlow()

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

    /** Opens what a row of a map leads to. The [title] is what to show until it is here. */
    fun open(tab: Tab, link: MapLink, title: String) {
        if (link is MapLink.OfDashboard) openDashboard(tab, link.type, link.id, title)
    }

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

    /** The user's home may have changed since the app asked last. */
    internal fun show(next: Home) {
        if (next == home) return
        home = next
        path(Tab.HOME).forEach { it.close() }
        current.update { it + (Tab.HOME to listOf(first(next))) }
        // Nothing of the dashboards stays while the user may not see them.
        if (next is Home.NoDashboards) {
            path(Tab.DASHBOARDS).forEach { it.close() }
            current.update { it + (Tab.DASHBOARDS to listOf(folder(null, ""))) }
        }
    }

    internal fun close() = scope.cancel()

    private fun first(home: Home): Screen = when (home) {
        is Home.Dashboard -> dashboard(DashboardType.AUTHORED, home.id, home.title, null, Feature.HOME_DASHBOARD)

        // Only the server knows whether the app can show it.
        is Home.Package ->
            dashboard(DashboardType.PACKAGE, home.id, home.link.title, null, Feature.HOME_DASHBOARD) {
                if (this.home == home) replaceHome(favorites(home.link))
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

    private fun path(tab: Tab): List<Screen> = current.value.getValue(tab)

    private fun push(tab: Tab, screen: Screen) = current.update { it + (tab to it.getValue(tab) + screen) }

    /** Leaves the first [count] screens of the path. */
    private fun keep(tab: Tab, count: Int) {
        val path = path(tab)
        path.drop(count).forEach { it.close() }
        current.update { it + (tab to path.take(count)) }
    }
}

internal fun CoroutineScope.child() = CoroutineScope(coroutineContext + SupervisorJob(coroutineContext.job))
