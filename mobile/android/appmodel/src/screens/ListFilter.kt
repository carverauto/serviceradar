package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.ExploreQuery
import com.serviceradar.mobile.explore.Group
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** The chips and the search field of a [list], which make its query. [onChange] is called for each other query. */
class ListFilter internal constructor(
    val list: ExploreList,
    text: String,
    private val scope: CoroutineScope,
    private val onChange: () -> Unit,
) {
    /**
     * [text] is the query as the server gets it, and [query] is what the chips show of it. Without that the
     * query is the user's own. [typed] is in the search field.
     */
    data class State(val text: String, val query: ExploreQuery?, val typed: String) {
        /** What to say below the search field. */
        val hint: String?
            get() = query?.hint(typed)

        /** The list as it is without any filter of the user. */
        val isPlain: Boolean
            get() = query != null && query == ExploreQuery(query.list)
    }

    private val current = MutableStateFlow(ExploreQuery.read(list, text).let { State(text, it, it?.search.orEmpty()) })
    private var pause: Job? = null

    val state: StateFlow<State> = current.asStateFlow()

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

    /** Takes everything back that the user has chosen and typed. */
    fun reset() {
        pause?.cancel()
        show(ExploreQuery(list), "")
    }

    private fun change(edit: (ExploreQuery) -> ExploreQuery) {
        pause?.cancel()
        val (_, query, typed) = current.value
        // Text that cannot be searched for leaves the search as it was.
        if (query != null) show(edit(query.searching(typed) ?: query), typed)
    }

    private fun show(query: ExploreQuery, typed: String) {
        val isSame = query.text == current.value.text
        current.value = State(query.text, query, typed)
        if (!isSame) onChange()
    }

    private companion object {
        const val PAUSE_MILLIS = 300L
    }
}
