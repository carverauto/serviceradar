package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.ExploreQuery
import com.serviceradar.mobile.explore.Group
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.everySecond
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** The rows of a list, with the chips and the search field that make its query. */
class ListScreen internal constructor(
    val list: ExploreList,
    text: String,
    services: Services,
    private val scope: CoroutineScope,
) : Screen(list.feature) {
    /**
     * [text] is the query as the server gets it, and [query] is what the chips show of it. Without that the
     * query is the user's own. [typed] is in the search field.
     */
    data class State(val text: String, val query: ExploreQuery?, val typed: String) {
        /** What to say below the search field. */
        val hint: String?
            get() = query?.hint(typed)
    }

    private val current = MutableStateFlow(ExploreQuery.read(list, text).let { State(text, it, it?.search.orEmpty()) })
    private var isOpen = false
    private var pause: Job? = null

    val state: StateFlow<State> = current.asStateFlow()
    val rows = RowList(services.srql, scope, services.clock)

    override suspend fun whileShown() {
        if (!isOpen) {
            isOpen = true
            load()
        }
        everySecond(rows::refreshIfDue)
    }

    /** Called with every letter. Searches when the user stops typing for a moment. */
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

    fun choose(time: TimeRange) = change { it.copy(time = time) }

    fun removeScope() = change { it.copy(scope = null) }

    /** Shows the list as it is without any filter of the user. */
    fun reset() = show(ExploreQuery(list), "")

    private fun change(edit: (ExploreQuery) -> ExploreQuery) {
        pause?.cancel()
        val (_, query, typed) = current.value
        // Text that cannot be searched for leaves the search as it was.
        if (query != null) show(edit(query.searching(typed) ?: query), typed)
    }

    private fun show(query: ExploreQuery, typed: String) {
        val isSame = query.text == current.value.text
        current.value = State(query.text, query, typed)
        if (!isSame) load()
    }

    private fun load() = rows.open(current.value.text, list.pageSize)

    override fun alertChanged(alert: Alert) {
        if (list == ExploreList.ALERTS) rows.change(alert::mergedInto)
    }

    override fun close() = scope.cancel()

    private companion object {
        const val PAUSE_MILLIS = 300L
    }
}

/** The answer to a query that no list can show. It stays as it is until the user pulls. */
class ResultScreen internal constructor(val text: String, services: Services, private val scope: CoroutineScope) :
    Screen(Feature.QUERY_EDITOR) {
    val rows = RowList(services.srql, scope, services.clock)
    val details = Details<RowView>()
    private var isOpen = false

    override suspend fun whileShown() {
        if (isOpen) return
        isOpen = true
        rows.open(text, PAGE_SIZE)
    }

    override fun close() = scope.cancel()

    private companion object {
        const val PAGE_SIZE = 100
    }
}

internal val ExploreList.feature: Feature
    get() = when (this) {
        ExploreList.DEVICES -> Feature.DEVICE_LIST
        ExploreList.ALERTS -> Feature.ALERT_LIST
        ExploreList.LOGS -> Feature.LOGS
        ExploreList.EVENTS -> Feature.EVENTS
        ExploreList.TRACES -> Feature.TRACES
        ExploreList.METRICS -> Feature.METRICS
        ExploreList.FLOWS -> Feature.FLOWS
    }
