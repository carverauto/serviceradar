package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.cameras.CameraListView
import com.serviceradar.mobile.cameras.CameraQuery
import com.serviceradar.mobile.cameras.CameraStart
import com.serviceradar.mobile.cameras.Still
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.PagedState
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.explore.CameraTally
import com.serviceradar.mobile.explore.Group
import com.serviceradar.mobile.explore.PartQuery
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.RowPage
import com.serviceradar.mobile.explore.Stale
import com.serviceradar.mobile.explore.everySecond
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** The cameras of the installation, with their stills. */
class CameraListScreen internal constructor(
    private val services: Services,
    private val scope: CoroutineScope,
    private val isHome: Boolean = false,
) : Screen(Feature.CAMERA_LIST) {
    /** [typed] is in the search field, and [query] has it when the user stops typing for a moment. */
    data class State(val query: CameraQuery = CameraQuery(), val typed: String = "")

    private val current = MutableStateFlow(State())
    private val first = MutableStateFlow<CameraStart?>(null)
    private val seen = MutableStateFlow(emptySet<String>())
    private val pictures = services.cameras.stills
    private val rounds = Rounds(scope, services.clock, ::askForAll)
    private val old = MutableStateFlow<Stale?>(null)
    private var tiles = emptyList<String>()
    private var answeredAt = Instant.EPOCH
    private var isVisible = false
    private var isOpen = false
    private var pause: Job? = null

    val state: StateFlow<State> = current.asStateFlow()

    /** Null with a search or a filter, and when the server did not count the cameras. */
    val start: StateFlow<CameraStart?> = first.asStateFlow()

    /** The cameras that are online. Without a [start] they are all that match. */
    val rows = RowList(services.srql, scope, services.clock)
    val isAsking: StateFlow<Boolean> = rounds.isAsking

    /** Why the numbers, or the cameras that are not online, are not newer. */
    val stale: StateFlow<Stale?> = old.asStateFlow()

    /** By the ID of the camera, which is the key of its row. */
    val stills: StateFlow<Map<String, Still>> = pictures.state

    /** Of all cameras the user has seen, so that a filter does not take the other choices away. */
    val vendors: StateFlow<Set<String>> = seen.asStateFlow()

    override suspend fun whileShown() {
        if (!isOpen) {
            isOpen = true
            scope.launch { rows.state.collect { state -> state.pages.forEach { remember(it.result.rows) } } }
            load()
        }
        isVisible = true
        try {
            everySecond {
                // With more pages the user would lose their place.
                val isShort = rows.state.value.pages.size < 2
                if (!current.value.query.isPlain) {
                    rows.refreshIfDue()
                } else if (isShort) {
                    rounds.refreshIfDue()
                }
                pictures.see(this, tiles)
            }
        } finally {
            isVisible = false
            pictures.leave(this)
        }
    }

    /** What the list shows. [name] is that of the installation, and [describe] tells the user why a request failed. */
    fun view(
        state: PagedState<RowPage>,
        start: CameraStart?,
        isAsking: Boolean,
        name: String,
        describe: (ApiException) -> String,
    ): CameraListView = when {
        start != null -> CameraListView.of(start, state, isAsking, describe)

        else -> {
            val query = current.value.query
            CameraListView.of(state, query, query.emptyText(name), isAsking, faultsFirst = isHome, describe)
        }
    }

    /** The user sees the tiles of these [cameras], and no others. */
    fun see(cameras: List<String>) {
        tiles = cameras
        if (isVisible) pictures.see(this, cameras)
    }

    fun refresh() = if (current.value.query.isPlain) rounds.refresh() else rows.refresh()

    /** Repeats what failed. */
    fun retry() = if (rows.state.value.run { pages.isEmpty() || failure == null }) refresh() else rows.retry()

    /** Called with every letter. */
    fun search(typed: String) {
        pause?.cancel()
        if (typed == current.value.typed) return
        current.value = current.value.copy(typed = typed)
        pause =
            scope.launch {
                delay(PAUSE_MILLIS)
                change { it }
            }
    }

    /** A null [choice] takes the choice of the [group] back. */
    fun choose(group: Group, choice: String?) = change { it.choosing(group, choice) }

    /** Shows only the cameras that are not online, all of them. */
    fun showNotOnline() = show(CameraQuery.NOT_ONLINE)

    /** Takes everything back that the user has chosen and typed. */
    fun showAll() = show(CameraQuery())

    private fun show(query: CameraQuery) {
        pause?.cancel()
        val isSame = query == current.value.query
        current.value = State(query)
        if (!isSame) load()
    }

    private fun change(edit: (CameraQuery) -> CameraQuery) {
        pause?.cancel()
        val (query, typed) = current.value
        val next = edit(query.searching(typed))
        current.value = State(next, typed)
        if (next.text != query.text) load()
    }

    private fun load() {
        if (current.value.query.isPlain) {
            rounds.start()
        } else {
            rounds.stop()
            first.value = null
            old.value = null
            rows.open(current.value.query.text, CameraQuery.PAGE_SIZE)
        }
    }

    /** First the numbers, because they say what else to ask for. What does not come stays as it was. */
    private suspend fun askForAll(): ApiException? {
        val before = first.value?.takeIf { it.notOnline != null }
        val counts = attempt { CameraTally.of(ask(CameraQuery.BY_STATE)) }
        var failure = counts.exceptionOrNull() as ApiException?
        val tally = (if (failure == null) counts.getOrNull() else before?.tally) ?: return showList(failure)
        if (tally.online > 0) rows.reload(CameraQuery.ONLINE.text, CameraQuery.PAGE_SIZE) else rows.clear()
        first.value = CameraStart(tally, if (tally.notOnline == 0) emptyList() else before?.notOnline)
        if (tally.notOnline > 0) {
            val others = attempt { ask(CameraQuery.NOT_ONLINE_FIRST) }
            failure = failure ?: others.exceptionOrNull() as ApiException?
            val notOnline = others.getOrNull() ?: before?.notOnline ?: return showList(failure)
            remember(notOnline)
            first.value = CameraStart(tally, notOnline)
        }
        if (failure == null) answeredAt = services.clock.instant()
        old.value = failure?.let { Stale(it, answeredAt) }
        return failure
    }

    /** One list of all cameras stands in for the numbers, which never came. */
    private fun showList(failure: ApiException?): ApiException? {
        first.value = null
        old.value = null
        rows.reload(CameraQuery().text, CameraQuery.PAGE_SIZE)
        return failure
    }

    private suspend fun ask(query: PartQuery): List<SrqlRow> = services.srql.query(query.text, limit = query.limit).rows

    private fun remember(rows: List<SrqlRow>) {
        seen.value += rows.mapNotNull { Camera.of(it)?.vendor }
    }

    override fun close() = scope.cancel()

    private companion object {
        const val PAUSE_MILLIS = 300L
    }
}
