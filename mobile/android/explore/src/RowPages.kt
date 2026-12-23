package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.ResultPage
import com.serviceradar.mobile.dashboards.SrqlResult
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import java.time.Instant

/** One page of a list, and when it came. */
class RowPage(val result: SrqlResult, val loadedAt: Instant) : ResultPage<String> {
    override val next: String?
        get() = result.next

    fun mapRows(change: (SrqlRow) -> SrqlRow) = RowPage(result.mapRows(change), loadedAt)
}

object RowPages {
    /**
     * The rows of all [pages] in order. New data on the server moves the old rows down, so that a page can
     * start with rows of the page before it: they are shown once.
     */
    fun rows(pages: List<RowPage>, read: (SrqlRow, loadedAt: Instant) -> ExploreRow): List<ExploreRow> {
        val shown = mutableSetOf<String>()
        return pages.flatMap { page -> page.result.rows.map { read(it, page.loadedAt) } }
            .filter { it.key == null || shown.add(it.key) }
    }

    /**
     * How old the [pages] of a list are, and what makes them newer. Null while there are none. [refreshes]
     * tells whether the screen loads the first page again by itself.
     */
    fun age(pages: List<RowPage>, refreshes: Boolean, formats: Formats): String? {
        val time = formats.time(pages.firstOrNull()?.loadedAt ?: return null)
        val isFresh = refreshes && pages.size == 1
        return "Updated $time. " + if (isFresh) "Refreshes every minute." else "Pull down to refresh."
    }
}
