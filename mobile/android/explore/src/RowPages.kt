package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.PagedState
import com.serviceradar.mobile.dashboards.ResultPage
import com.serviceradar.mobile.dashboards.SrqlResult
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.state.InstallationState
import java.time.Duration
import java.time.Instant

/** One page of a list, and when it came. */
class RowPage(val result: SrqlResult, val loadedAt: Instant) : ResultPage<String> {
    override val next: String?
        get() = result.next

    fun mapRows(change: (SrqlRow) -> SrqlRow) = RowPage(result.mapRows(change), loadedAt)

    fun ordered(order: (List<SrqlRow>) -> List<SrqlRow>) = RowPage(result.ordered(order), loadedAt)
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

    /** "Updated 11:38." when the user has gone on in a list, so that it does not refresh. Null while it is new. */
    fun oldAge(pages: List<RowPage>, formats: Formats, now: Instant): String? = pages.firstOrNull()?.loadedAt
        ?.takeIf { Duration.between(it, now) > InstallationState.OLD }?.let { "Updated ${formats.moment(it, now)}." }
}

/** Why what is shown is not newer, and when the last good answers came. */
data class Stale(val error: ApiException, val since: Instant) {
    /** "host01.example.com cannot be reached. Check your connection, then try again. This is from 11:58." */
    fun text(describe: (ApiException) -> String, formats: Formats, now: Instant): String =
        "${describe(error)} This is from ${formats.moment(since, now)}."

    companion object {
        /** Of the rows of a list and of the [numbers] above it. Null while all is new, and without rows. */
        fun of(numbers: Stale?, rows: PagedState<RowPage>): Stale? {
            val loadedAt = rows.pages.firstOrNull()?.loadedAt ?: return null
            val error = numbers?.error ?: rows.failure?.takeIf { !rows.lacksMore } ?: return null
            return Stale(error, minOf(numbers?.since ?: loadedAt, loadedAt))
        }
    }
}
