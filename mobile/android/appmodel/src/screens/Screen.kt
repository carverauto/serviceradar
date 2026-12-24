package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Availability
import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.Dashboard
import com.serviceradar.mobile.dashboards.DashboardType
import com.serviceradar.mobile.dashboards.DashboardsApi
import com.serviceradar.mobile.dashboards.FolderPage
import com.serviceradar.mobile.dashboards.OpenDashboard
import com.serviceradar.mobile.dashboards.PagedList
import com.serviceradar.mobile.dashboards.SearchPage
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.explore.Alert
import java.time.Clock
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/** A screen of a tab. It asks the server for nothing until the user sees it. */
sealed class Screen(val feature: Feature) {
    /** Tells it apart from every other screen, also from an earlier one of the same dashboard. */
    val key: String = UUID.randomUUID().toString()

    /** Runs while the user sees the screen, and is cancelled when they do not. */
    open suspend fun whileShown() = Unit

    /** The user went to another screen, and this one gives back what takes much memory. */
    open fun left() = Unit

    /** The user changed a favorite, here or on another screen. */
    internal open fun favoriteChanged(type: DashboardType, id: String, isFavorite: Boolean) = Unit

    /** The user changed an alert, here or on another screen. */
    internal open fun alertChanged(alert: Alert) = Unit

    internal open fun close() = Unit
}

class NoDashboardsScreen(val availability: Availability?) : Screen(Feature.HOME_DASHBOARD)

/** What a folder holds. The root has no [id]. */
class FolderScreen internal constructor(
    val id: String?,
    val title: String,
    private val api: DashboardsApi,
    private val scope: CoroutineScope,
) : Screen(Feature.DASHBOARD_CATALOG) {
    val list = PagedList<Int, FolderPage>(scope)
    private var isOpen = false

    override suspend fun whileShown() {
        if (isOpen) return
        isOpen = true
        list.open { page -> api.folder(id, page ?: 0) }
    }

    override fun favoriteChanged(type: DashboardType, id: String, isFavorite: Boolean) {
        list.change { it.withFavorite(type, id, isFavorite) }
        // Only the server knows where a new favorite goes. A user who is further down stays there.
        if (isFavorite && this.id == null && list.state.value.pages.size == 1) list.refresh()
    }

    override fun close() = scope.cancel()
}

/** The favorites, below the [link] to the user's home dashboard when there is one. */
class FavoritesScreen internal constructor(val link: Home.Link?, private val root: FolderScreen) :
    Screen(Feature.HOME_DASHBOARD) {
    val list = root.list

    override suspend fun whileShown() = root.whileShown()

    override fun favoriteChanged(type: DashboardType, id: String, isFavorite: Boolean) =
        root.favoriteChanged(type, id, isFavorite)

    override fun close() = root.close()
}

class SearchScreen internal constructor(private val api: DashboardsApi, private val scope: CoroutineScope) :
    Screen(Feature.DASHBOARD_SEARCH) {
    val list = PagedList<Int, SearchPage>(scope)

    private val searched = MutableStateFlow("")
    private var pause: Job? = null

    /** What [list] is about. Empty before the first search. */
    val query: StateFlow<String> = searched.asStateFlow()

    /** Called with every letter. Searches when the user stops typing for a moment. */
    fun search(typed: String) {
        pause?.cancel()
        val next = typed.trim()
        if (next == searched.value) return
        if (next.isEmpty()) {
            searched.value = next
            return list.clear()
        }
        pause =
            scope.launch {
                delay(PAUSE_MILLIS)
                searched.value = next
                list.open { page -> api.search(next, page ?: 0) }
            }
    }

    override fun favoriteChanged(type: DashboardType, id: String, isFavorite: Boolean) =
        list.change { it.withFavorite(type, id, isFavorite) }

    override fun close() = scope.cancel()

    private companion object {
        const val PAUSE_MILLIS = 300L
    }
}

/**
 * An authored dashboard as it is shown in [folderId], or a package that has a mobile view.
 *
 * It calls [onMissing] when the server has no such dashboard for the app.
 */
class DashboardScreen internal constructor(
    val type: DashboardType,
    val id: String,
    title: String,
    val folderId: String?,
    feature: Feature,
    private val api: DashboardsApi,
    private val scope: CoroutineScope,
    private val clock: Clock,
    private val onMissing: () -> Unit,
) : Screen(feature) {
    /**
     * [isFavorite] is null until it is known. [open] stays null until the definition is here, and is
     * another one when somebody changed the dashboard. [fullDashboard] is where the browser shows all of a
     * package, also one that the app cannot show; null for a dashboard that the app shows completely.
     */
    data class State(
        val title: String,
        val fullDashboard: WebPath?,
        val isFavorite: Boolean? = null,
        val open: OpenDashboard? = null,
        val isLoading: Boolean = false,
        val failure: ApiException? = null,
    )

    private val current = MutableStateFlow(State(title, fullDashboard(WebPath.parse("/dashboards/$id"))))
    val state: StateFlow<State> = current.asStateFlow()
    val details = Details<PanelRow>()

    override suspend fun whileShown() {
        load()
        current.map { it.open }.distinctUntilChanged().collectLatest { it?.keepFresh() }
    }

    /** Asks for the definition, unless it is here or on its way. */
    fun load() {
        if (current.value.open == null) ask()
    }

    private fun ask() {
        if (current.value.isLoading) return
        current.update { it.copy(isLoading = true, failure = null) }
        scope.launch {
            try {
                val dashboard = api.dashboard(id, folderId, type)
                ensureActive()
                show(dashboard)
            } catch (e: ApiException) {
                ensureActive()
                val isMissing = e is ApiException.NotFound
                // What is on the screen stays when the server cannot be asked about it.
                val open = current.value.open.takeUnless { isMissing }
                if (isMissing) current.value.open?.close()
                current.update { it.copy(open = open, isLoading = false, failure = e.takeIf { open == null }) }
                if (isMissing) onMissing()
            }
        }
    }

    private fun show(dashboard: Dashboard) {
        // Loading the panels of the same definition again would not bring a missing one back.
        val before = current.value.open
        val open = before?.takeIf { it.dashboard.hasSameContentAs(dashboard) }
            ?: OpenDashboard(dashboard, api, scope, clock, onPanelGone = ::ask).also { before?.close() }
        current.value = State(dashboard.title, fullDashboard(dashboard.webPath), dashboard.isFavorite, open)
    }

    private fun fullDashboard(page: WebPath?) = page.takeIf { type == DashboardType.PACKAGE }

    override fun left() {
        current.value.open?.dropMaps()
    }

    override fun favoriteChanged(type: DashboardType, id: String, isFavorite: Boolean) {
        if (type == this.type && id == this.id) current.update { it.copy(isFavorite = isFavorite) }
    }

    override fun close() = scope.cancel()
}
