package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.appmodel.SavedQueryList
import com.serviceradar.mobile.explore.SrqlCatalog
import com.serviceradar.mobile.explore.SrqlText
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update

/** The menu of the Observe tab. */
class ObserveScreen internal constructor() : Screen(Feature.QUERY_EDITOR)

class SavedQueriesScreen internal constructor(val queries: SavedQueryList) : Screen(Feature.SAVED_QUERIES) {
    override suspend fun whileShown() = queries.load()
}

/** A query as text. Nothing is sent before the user runs it. */
class EditorScreen internal constructor(text: String, private val services: Services) : Screen(Feature.QUERY_EDITOR) {
    /** [problem] says why the text cannot run. [suggestions] are for the word before the [cursor]. */
    data class State(
        val text: String,
        val cursor: Int = text.length,
        val suggestions: List<SrqlCatalog.Suggestion> = emptyList(),
        val problem: String? = null,
    )

    private val current = MutableStateFlow(State(text))
    private var catalog: SrqlCatalog? = null

    val state: StateFlow<State> = current.asStateFlow()

    /** The user keeps queries here. */
    val savedQueries: SavedQueryList = services.savedQueries

    override suspend fun whileShown() {
        savedQueries.load()
        catalog = services.catalog()
        // The user may have started to type before it was here.
        current.update { it.copy(suggestions = suggestions(it.text, it.cursor)) }
    }

    /** Called when the text or the place of the cursor changes. */
    fun edit(text: String, cursor: Int) = current.update {
        State(text, cursor, suggestions(text, cursor), it.problem.takeIf { _ -> text == it.text })
    }

    fun complete(suggestion: SrqlCatalog.Suggestion) =
        edit(suggestion.appliedTo(current.value.text), suggestion.cursorAfter)

    /** Whether the text says what to search. Tells the user when it does not. */
    internal fun canRun(): Boolean {
        val isComplete = SrqlText.entity(current.value.text) != null
        current.update { it.copy(problem = NOTHING_TO_SEARCH.takeIf { !isComplete }) }
        return isComplete
    }

    private fun suggestions(text: String, cursor: Int) = catalog?.suggestions(text, cursor).orEmpty()

    companion object {
        /** What an editor for a new query has. */
        const val START = "in:devices "
        private const val NOTHING_TO_SEARCH = "Start with what to search, for example in:logs."
    }
}
