package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.PagedState
import com.serviceradar.mobile.dashboards.PagedState.Loading
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.needsStarRocks
import java.time.Instant

/** What a list of rows shows, apart from its header. */
data class RowsView(
    val rows: List<ExploreRow>,
    /** Nothing is here yet. */
    val isLoading: Boolean,
    val isRefreshing: Boolean,
    /** Why the newest request failed. The rows are older then. */
    val failure: String?,
    /** What to say when there is an answer without rows. */
    val empty: String?,
    /** What the server says about these rows. */
    val note: String?,
    val canRetry: Boolean,
    /** The server did not accept the query. The user has to change it. */
    val isRefused: Boolean,
    /** The next page can be loaded when the user gets to the end. */
    val hasMore: Boolean,
) {
    companion object {
        /** [empty] is what to say when nothing matches. [describe] tells the user why a request failed. */
        fun of(
            state: PagedState<RowPage>,
            empty: String,
            describe: (ApiException) -> String,
            read: (SrqlRow, loadedAt: Instant) -> ExploreRow,
        ): RowsView {
            val rows = RowPages.rows(state.pages, read)
            val failure = state.failure
            val isRefused = failure is ApiException.Rejected && !failure.needsStarRocks
            return RowsView(
                rows,
                isLoading = state.pages.isEmpty() && failure == null,
                isRefreshing = state.pages.isNotEmpty() && state.loading == Loading.FIRST,
                failure = failure?.let(describe),
                empty = empty.takeIf { rows.isEmpty() && state.pages.isNotEmpty() && !state.hasMore },
                note = state.pages.firstNotNullOfOrNull { it.result.notice },
                canRetry = failure != null,
                isRefused = isRefused,
                hasMore = state.hasMore && failure == null,
            )
        }
    }
}
