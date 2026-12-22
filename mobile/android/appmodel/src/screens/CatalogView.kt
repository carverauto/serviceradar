package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.DashboardEntry
import com.serviceradar.mobile.dashboards.DashboardType
import com.serviceradar.mobile.dashboards.Folder
import com.serviceradar.mobile.dashboards.FolderLink
import com.serviceradar.mobile.dashboards.FolderPage
import com.serviceradar.mobile.dashboards.PagedState
import com.serviceradar.mobile.dashboards.SearchPage

/** What a list of folders and dashboards shows. */
data class CatalogView(
    val sections: List<Section>,
    /** Stands in place of the sections when there are none. */
    val message: String?,
    /** Why the last request failed, although there are sections. */
    val notice: String?,
    val canRetry: Boolean,
    /** There is nothing to show yet. */
    val isLoading: Boolean,
    val isRefreshing: Boolean,
    /** The user can scroll on. */
    val hasMore: Boolean,
) {
    data class Section(val title: String, val rows: List<Row>)

    /** [key] is unique in the list. */
    sealed interface Row {
        val key: String
        val title: String
        val detail: String?

        data class OfFolder(val folder: Folder, override val detail: String?) : Row {
            override val key = "folder/${folder.id}"
            override val title = folder.title
        }

        data class OfDashboard(val entry: DashboardEntry, override val key: String, override val detail: String?) :
            Row {
            override val title = entry.title
            val opensInBrowser = entry.type == DashboardType.PACKAGE
        }
    }

    companion object {
        /** [describe] tells the user why a request failed. */
        fun folder(state: PagedState<FolderPage>, describe: (ApiException) -> String): CatalogView = view(
            state,
            listOf(
                Section("Favorites", dashboards("favorite", state.pages.flatMap { it.favorites }, withPath = true)),
                Section("Folders", folders(state.pages.flatMap { it.folders }, withPath = false)),
                Section("Dashboards", dashboards("dashboard", state.pages.flatMap { it.dashboards }, withPath = false)),
                Section("Templates", dashboards("template", state.pages.flatMap { it.templates }, withPath = false)),
            ),
            state.pages.firstOrNull()?.let {
                if (it.folder == null) "There are no dashboards yet." else "This folder is empty."
            },
            describe,
        )

        fun favorites(state: PagedState<FolderPage>, describe: (ApiException) -> String): CatalogView {
            val rows = dashboards("favorite", state.pages.flatMap { it.favorites }, withPath = true)
            val view =
                view(
                    state,
                    listOf(Section("Favorites", rows)),
                    "You have no favorites yet. Mark a dashboard as a favorite to see it here."
                        .takeIf { state.pages.isNotEmpty() },
                    describe,
                )
            // The other lists of the root go on after the last favorite.
            return view.copy(hasMore = view.hasMore && state.pages.last().favorites.isNotEmpty())
        }

        /** [query] is what was searched for, and empty before the first search. */
        fun search(query: String, state: PagedState<SearchPage>, describe: (ApiException) -> String): CatalogView =
            view(
                state,
                listOf(
                    Section("Folders", folders(state.pages.flatMap { it.folders }, withPath = true)),
                    Section("Dashboards", dashboards("dashboard", state.pages.flatMap { it.dashboards }, true)),
                ),
                if (query.isEmpty()) "Search for folders and dashboards." else "Nothing was found for \"$query\".",
                describe,
            )

        /** The folders on the way to this one, without itself. */
        fun parents(state: PagedState<FolderPage>): List<FolderLink> {
            val page = state.pages.firstOrNull() ?: return emptyList()
            return page.breadcrumbs.filter { it.id != page.folder?.id }
        }

        /** [empty] is what to say about an empty list, or null when that is not known yet. */
        private fun view(
            state: PagedState<*>,
            sections: List<Section>,
            empty: String?,
            describe: (ApiException) -> String,
        ): CatalogView {
            val shown = sections.filter { it.rows.isNotEmpty() }
            val failure = state.failure?.let(describe)
            val isLoading = shown.isEmpty() && failure == null && (empty == null || state.loading != null)
            return CatalogView(
                sections = shown,
                message = if (shown.isEmpty() && !isLoading) failure ?: empty else null,
                notice = failure?.takeIf { shown.isNotEmpty() },
                canRetry = failure != null,
                isLoading = isLoading,
                isRefreshing = shown.isNotEmpty() && state.loading == PagedState.Loading.FIRST,
                hasMore = state.hasMore && failure == null,
            )
        }

        /** A list that changed between two pages can have an entry on both. */
        private fun folders(folders: List<Folder>, withPath: Boolean): List<Row> = folders.distinctBy { it.id }
            .map { Row.OfFolder(it, if (withPath) pathText(it.path) else null) }

        private fun dashboards(list: String, entries: List<DashboardEntry>, withPath: Boolean): List<Row> =
            entries.distinctBy { it.type to it.id }.map {
                val detail = if (withPath) pathText(it.path) ?: it.description else it.description
                Row.OfDashboard(it, "$list/${it.type}/${it.id}", detail?.ifBlank { null })
            }

        private fun pathText(path: List<FolderLink>): String? = path.joinToString(" / ") { it.title }.ifEmpty { null }
    }
}
