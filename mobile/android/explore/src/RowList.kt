package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.PagedList
import com.serviceradar.mobile.dashboards.PagedState
import com.serviceradar.mobile.dashboards.SrqlApi
import com.serviceradar.mobile.dashboards.SrqlRow
import java.time.Clock
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.StateFlow

/** The rows of one query, page by page. Call it only from the thread that [scope] runs on. */
class RowList(private val api: SrqlApi, scope: CoroutineScope, private val clock: Clock) {
    private val list = PagedList<String, RowPage>(scope)
    private var pauseUntil = Instant.MIN

    /** What the rows are the answer to. */
    var query: String? = null
        private set

    /** A refresh that failed leaves the page as old as it was. */
    private var lastTry = Instant.EPOCH

    val state: StateFlow<PagedState<RowPage>> = list.state

    /**
     * Shows the rows of [query] in pages of [pageSize]. A query that has a limit itself gives one page,
     * because the server would otherwise start its limit again on each page.
     */
    fun open(query: String, pageSize: Int) {
        this.query = query
        val limit = SrqlText.limit(query)
        list.open { cursor ->
            try {
                val result = api.query(query, cursor, limit?.coerceAtMost(MAX_ROWS) ?: pageSize)
                val before = if (cursor == null) 0 else rowCount(state.value.pages)
                val isLast = limit != null || before + result.rows.size >= MAX_KEPT
                RowPage(if (isLast) result.asLastPage() else result, clock.instant())
            } catch (e: ApiException.ServerUnavailable) {
                pauseUntil = clock.instant().plusSeconds(e.retryAfterSeconds ?: 0)
                throw e
            }
        }
    }

    /** Loads the rows of [query]. When these are here already they stay until the new ones come. */
    fun reload(query: String, pageSize: Int) = if (query == this.query) refresh() else open(query, pageSize)

    /** Shows nothing until the next [open]. */
    fun clear() {
        query = null
        list.clear()
    }

    fun loadMore() = list.loadMore()

    fun refresh() = list.refresh()

    fun retry() = list.retry()

    /**
     * Loads the first page again when it is a minute old. With more pages the user would lose their
     * place.
     */
    fun refreshIfDue() {
        val page = state.value.pages.singleOrNull() ?: return
        val isBusy = state.value.loading != null
        val now = clock.instant()
        if (isBusy || now < pauseUntil || now < page.loadedAt + REFRESH || now < lastTry + REFRESH) return
        lastTry = now
        refresh()
    }

    fun change(edit: (SrqlRow) -> SrqlRow) = list.change { it.mapRows(edit) }

    companion object {
        /** The most rows that the app asks for at once. */
        const val MAX_ROWS = 500

        /** A list ends here, because the phone keeps all of its rows. */
        private const val MAX_KEPT = 10_000

        /** Why the answer to [query] has no more rows. Null when these are all, or when the user can scroll on. */
        fun note(query: String, pages: List<RowPage>): String? {
            val limit = SrqlText.limit(query)
            val rows = rowCount(pages)
            return when {
                limit != null -> "Showing the first $MAX_ROWS rows.".takeIf { limit > MAX_ROWS && rows > 0 }
                rows >= MAX_KEPT -> "Showing the first 10,000 rows."
                else -> null
            }
        }

        private fun rowCount(pages: List<RowPage>) = pages.sumOf { it.result.rows.size }
    }
}
