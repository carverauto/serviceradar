package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.screens.CatalogView
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.FolderPage
import com.serviceradar.mobile.dashboards.PagedState
import com.serviceradar.mobile.dashboards.PagedState.Loading
import com.serviceradar.mobile.dashboards.SearchPage
import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What a list of dashboards shows in each of its states. */
class CatalogViewTest {
    private val offline = ApiException.Offline(IOException())

    private fun entry(id: String, description: String? = null) =
        """{"type":"authored","id":"$id","title":"$id","description":${description?.let { "\"$it\"" }},"favorite":true,
            "template":false,"folder_id":null,"path":[{"id":"f-1","title":"SITE01"},{"id":"f-2","title":"Hall A"}],
            "web_path":"/dashboard/$id"}"""

    private fun page(dashboards: String = "", favorites: String = "", next: Int? = null, folder: String = "null") =
        FolderPage.decode(
            """{"folder":$folder,"breadcrumbs":[{"id":"f-1","title":"SITE01"},{"id":"f-2","title":"Hall A"}],
                "folders":[],"dashboards":[$dashboards],"templates":[],"favorites":[$favorites],"next_page":$next}"""
                .toByteArray(),
        )

    private fun folder(state: PagedState<FolderPage>) = CatalogView.folder(state) { "offline" }

    @Test
    fun anEntryOnTwoPagesIsShownOnce() {
        // The keys of a list must be unique, also for a favorite in the same folder.
        val pages = listOf(page(entry("a"), entry("a"), next = 1), page("${entry("a")},${entry("b")}"))
        val sections = folder(PagedState(pages)).sections
        assertEquals(listOf("Favorites" to 1, "Dashboards" to 2), sections.map { it.title to it.rows.size })
        assertEquals(3, sections.flatMap { it.rows }.map { it.key }.toSet().size)
    }

    @Test
    fun aRowSaysWhereADashboardIsOnlyOutsideItsFolder() {
        val rows = folder(PagedState(listOf(page(entry("a", "Core links"), entry("a", "Core links"))))).sections
        assertEquals(listOf("SITE01 / Hall A", "Core links"), rows.map { it.rows.single().detail })
    }

    @Test
    fun everyStateSaysWhatIsGoingOn() {
        // Before the first request nobody knows yet that there is nothing.
        for (state in listOf(PagedState(), PagedState<FolderPage>(loading = Loading.FIRST))) {
            for (waiting in listOf(folder(state), CatalogView.favorites(state) { "" })) {
                assertTrue(waiting.isLoading)
                assertNull(waiting.message)
            }
        }

        val failed = folder(PagedState(failure = offline))
        assertEquals("offline", failed.message)
        assertTrue(failed.canRetry)
        assertEquals("There are no dashboards yet.", folder(PagedState(listOf(page()))).message)
        val inner = page(folder = """{"id":"f-2","title":"Hall A"}""")
        assertEquals("This folder is empty.", folder(PagedState(listOf(inner))).message)

        // What is here stays while the list is loaded again and when that fails.
        val pages = listOf(page(entry("a"), next = 1))
        val refreshing = folder(PagedState(pages, Loading.FIRST))
        assertTrue(refreshing.isRefreshing && !refreshing.isLoading)
        assertFalse(folder(PagedState(pages, Loading.MORE)).isRefreshing)
        val stale = folder(PagedState(pages, failure = offline))
        assertEquals("offline", stale.notice)
        assertNull(stale.message)
        // The user asks for the next page again, not the list by itself.
        assertFalse(stale.hasMore)
        assertTrue(folder(PagedState(pages)).hasMore)
    }

    @Test
    fun favoritesDoNotPageThroughTheOtherDashboards() {
        fun view(vararg pages: FolderPage) = CatalogView.favorites(PagedState(pages.toList())) { "" }
        assertTrue(view(page(favorites = entry("a"), next = 1)).hasMore)
        assertFalse(view(page(favorites = entry("a"), next = 1), page(entry("b"), next = 2)).hasMore)
        assertTrue(checkNotNull(view(page(entry("b"))).message).startsWith("You have no favorites yet."))
    }

    @Test
    fun aSearchThatFindsNothingNamesIt() {
        val nothing = SearchPage.decode("""{"folders":[],"dashboards":[],"next_page":null}""".toByteArray())
        fun message(query: String, state: PagedState<SearchPage>) = CatalogView.search(query, state) { "" }.message
        assertEquals("Search for folders and dashboards.", message("", PagedState()))
        assertEquals("Nothing was found for \"uplink\".", message("uplink", PagedState(listOf(nothing))))
    }

    @Test
    fun theWayToAFolderLeavesItOut() {
        val page = page(folder = """{"id":"f-2","title":"Hall A"}""")
        assertEquals(listOf("SITE01"), CatalogView.parents(PagedState(listOf(page))).map { it.title })
        assertEquals(emptyList<Any>(), CatalogView.parents(PagedState()))
    }
}
