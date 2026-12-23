package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.PagedState
import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.explore.CameraState
import com.serviceradar.mobile.explore.CameraTally
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.explore.RowPage
import com.serviceradar.mobile.explore.RowsView
import java.util.Locale

/** What stands before the cameras that are online. */
data class CameraStart(
    val tally: CameraTally,
    /** The first ones. Null until they are here. */
    val notOnline: List<SrqlRow>?,
)

/** What a list of cameras shows. */
data class CameraListView(
    val rows: RowsView,
    /** "6 of 24 cameras are not online". Null when nothing was counted. */
    val sentence: String?,
    /** How many of the [rows] stand before the others because they are not online. */
    val faults: Int = 0,
    /** "48 more are not online". Null when all of them are here. */
    val moreNotOnline: String? = null,
) {
    /** The one to open beside the list. It gives a picture if there is one that does. Null until that is known. */
    val first: ExploreRow?
        get() = if (rows.isLoading) null else rows.rows.run { find { it.row.status == Severity.OK } ?: firstOrNull() }

    companion object {
        /** The cameras that the server counted. [online] are the pages of those that are online. */
        fun of(
            start: CameraStart,
            online: PagedState<RowPage>,
            isAsking: Boolean,
            describe: (ApiException) -> String,
        ): CameraListView {
            val view = RowsView.of(online, empty = "", describe) { row, _ -> Camera.listed(row) }
            val faults = CameraState.faultsFirst(start.notOnline.orEmpty()).map { Camera.listed(it) }
            val known = faults.mapNotNullTo(mutableSetOf()) { it.key }
            // A camera can change its state between two answers.
            val rows = faults + view.rows.filter { it.key !in known }
            val others = start.tally.notOnline - faults.size
            return CameraListView(
                view.copy(
                    // The first ones would push the others down.
                    rows = if (start.notOnline == null) emptyList() else rows,
                    isLoading = start.notOnline == null || (view.isLoading && start.tally.online > 0),
                    isRefreshing = isAsking,
                    empty = null,
                ),
                start.tally.sentence,
                faults.size,
                moreNotOnline = if (others <= 0 || start.notOnline == null) null else more(others),
            )
        }

        /** One list with all that match the [query]. Without any it says [empty]. */
        fun of(
            state: PagedState<RowPage>,
            query: CameraQuery,
            empty: String,
            isAsking: Boolean,
            faultsFirst: Boolean,
            describe: (ApiException) -> String,
        ): CameraListView {
            // Each page for itself, so that the next one moves no camera that the user looks at.
            val pages = if (!faultsFirst) state.pages else state.pages.map { it.ordered(CameraState::faultsFirst) }
            val view = RowsView.of(state.copy(pages = pages), empty, describe) { row, _ ->
                Camera.listed(row)
            }
            val sentence =
                if (query.isPlain) CameraTally.listed(view.rows.map { it.source }, view.hasMore).sentence else null
            return CameraListView(
                view.copy(isRefreshing = view.isRefreshing || (isAsking && !view.isLoading)),
                sentence,
            )
        }

        private fun more(count: Int) =
            "${"%,d".format(Locale.ENGLISH, count)} more ${if (count == 1) "is" else "are"} not online"
    }
}
