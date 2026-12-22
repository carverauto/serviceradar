package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.screens.CatalogView
import com.serviceradar.mobile.appmodel.screens.DashboardScreen
import com.serviceradar.mobile.appmodel.screens.FavoritesScreen
import com.serviceradar.mobile.appmodel.screens.FolderScreen
import com.serviceradar.mobile.appmodel.screens.NoDashboardsScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.appmodel.screens.SearchScreen
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.dashboards.DashboardEntry
import com.serviceradar.mobile.dashboards.DashboardType
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the user sees of the dashboards, and how they get from one screen to another. */
@OptIn(ExperimentalCoroutinesApi::class)
class ScreensTest {
    private val host = FakeInstallation("host01.example.com")
    private val asked = mutableListOf<String>()
    private val favorites = mutableSetOf("d-1")

    private fun entry(id: String, type: String = "authored") =
        """{"type":"$type","id":"$id","title":"Dashboard $id","description":null,"favorite":${id in favorites},
            "template":false,"folder_id":null,"path":[],"web_path":"/dashboard/$id"}"""

    private fun answer(path: String, request: HttpRequest): HttpResponse {
        asked += path
        return host.json(200, document(path, request))
    }

    private fun document(path: String, request: HttpRequest) = when {
        path == "/favorite" -> {
            val body = checkNotNull(request.body).decodeToString()
            val id = body.substringAfter("\"id\":\"").substringBefore("\"")
            val isFavorite = "\"favorite\":true" in body
            if (isFavorite) favorites += id else favorites -= id
            """{"favorite":$isFavorite}"""
        }

        path.startsWith("/authored/") -> {
            val id = path.removePrefix("/authored/").substringBefore("?")
            """{"id":"$id","title":"Dashboard $id","description":null,"favorite":${id in favorites},"template":false,
                "web_path":"/dashboard/$id","folder":null,"variables":[],"panels":[]}"""
        }

        path.startsWith("/search") -> """{"folders":[],"dashboards":[${entry("d-2")}],"next_page":null}"""

        else -> {
            val folder = Regex("folder=([^&]*)").find(path)?.groupValues?.get(1)
            """{"folder":${folder?.let { "{\"id\":\"$it\",\"title\":\"$it\"}" }},"breadcrumbs":[],
                "folders":[{"id":"f-1","title":"SITE01","path":[]}],
                "dashboards":[${entry("d-1")},${entry("d-2")},${entry("d-3", "package")}],"templates":[],
                "favorites":[${if (folder == null) favorites.joinToString { entry(it) } else ""}],"next_page":null}"""
        }
    }

    private fun TestScope.signedInPhone(): Phone {
        host.dashboards = ::answer
        val phone = Phone(this, FakeInternet(host))
        phone.app.start()
        phone.settle()
        phone.signInTo(host)
        return phone
    }

    private val Phone.screens: Screens
        get() = (state as AppState.Ready).screens

    private fun Phone.path(tab: Tab): List<Screen> = screens.paths.value.getValue(tab)

    /** The user looks at the screen until it is complete. */
    private inline fun <reified S : Screen> TestScope.see(phone: Phone, tab: Tab): S {
        val screen = phone.path(tab).last() as S
        val look = launch { screen.whileShown() }
        testScheduler.advanceTimeBy(5_000)
        look.cancel()
        return screen
    }

    private fun describe(e: ApiException) = e.message(host.host)

    private fun FolderScreen.view() = CatalogView.folder(list.state.value, ::describe)

    private fun CatalogView.titles() = sections.associate { section -> section.title to section.rows.map { it.title } }

    private fun CatalogView.entry(id: String): DashboardEntry = sections.flatMap { it.rows }
        .filterIsInstance<CatalogView.Row.OfDashboard>().first { it.entry.id == id }.entry

    @Test
    fun eachTabKeepsItsOwnWay() = runTest {
        val phone = signedInPhone()
        assertEquals("nothing is loaded before it is seen", emptyList<String>(), asked)
        val root = see<FolderScreen>(phone, Tab.DASHBOARDS)
        assertEquals(listOf("SITE01"), root.view().titles()["Folders"])

        val screens = phone.screens
        screens.openFolder(Tab.DASHBOARDS, "f-1", "SITE01")
        val folder = see<FolderScreen>(phone, Tab.DASHBOARDS)
        val entry = folder.view().entry("d-2")
        screens.open(Tab.DASHBOARDS, entry)
        // A second tap, and one on a dashboard that only the browser can show.
        screens.open(Tab.DASHBOARDS, entry)
        screens.open(Tab.DASHBOARDS, folder.view().entry("d-3"))
        val opened = see<DashboardScreen>(phone, Tab.DASHBOARDS)
        assertEquals("d-2", opened.state.value.open?.dashboard?.id)
        assertEquals(
            listOf(Feature.DASHBOARD_CATALOG, Feature.DASHBOARD_CATALOG, Feature.DASHBOARD_VIEW),
            phone.path(Tab.DASHBOARDS).map { it.feature },
        )
        assertEquals(1, phone.path(Tab.HOME).size)

        // The way back leads to the folder as it was left.
        val before = asked.size
        screens.back(Tab.DASHBOARDS)
        assertTrue(see<FolderScreen>(phone, Tab.DASHBOARDS) === folder)
        screens.openSearch(Tab.DASHBOARDS)
        screens.openFolder(Tab.DASHBOARDS, null, "")
        screens.back(Tab.DASHBOARDS)
        assertTrue(see<FolderScreen>(phone, Tab.DASHBOARDS) === root)
        assertEquals(before, asked.size)
    }

    @Test
    fun aFavoriteChangesEverywhereOnceTheServerHasIt() = runTest {
        val phone = signedInPhone()
        val screens = phone.screens
        val home = see<FavoritesScreen>(phone, Tab.HOME)
        val root = see<FolderScreen>(phone, Tab.DASHBOARDS)
        screens.open(Tab.DASHBOARDS, root.view().entry("d-2"))
        val dashboard = see<DashboardScreen>(phone, Tab.DASHBOARDS)
        assertEquals(false, dashboard.state.value.isFavorite)

        fun onHome() = CatalogView.favorites(home.list.state.value, ::describe).titles()["Favorites"].orEmpty()
        screens.setFavorite(DashboardType.AUTHORED, "d-2", true)
        // A second tap before the answer.
        screens.setFavorite(DashboardType.AUTHORED, "d-2", false)
        phone.settle()
        assertEquals(true, dashboard.state.value.isFavorite)
        assertEquals(listOf("Dashboard d-1", "Dashboard d-2"), onHome())
        assertTrue(root.view().entry("d-2").isFavorite)

        screens.setFavorite(DashboardType.AUTHORED, "d-1", false)
        phone.settle()
        assertEquals(listOf("Dashboard d-2"), onHome())

        host.isReachable = false
        screens.setFavorite(DashboardType.AUTHORED, "d-2", false)
        phone.settle()
        assertTrue(screens.favoriteNotSaved.value is ApiException.Offline)
        assertEquals(true, dashboard.state.value.isFavorite)
        screens.dismissFavoriteNotSaved()
        assertNull(screens.favoriteNotSaved.value)
    }

    @Test
    fun theSearchWaitsUntilTheUserStopsTyping() = runTest {
        val phone = signedInPhone()
        phone.screens.openSearch(Tab.DASHBOARDS)
        val search = phone.path(Tab.DASHBOARDS).last() as SearchScreen
        for (typed in listOf("u", "up", "up ", "uplink")) {
            search.search(typed)
            testScheduler.advanceTimeBy(100)
        }
        assertEquals("", search.query.value)
        phone.settle()
        assertEquals(listOf("/search?q=uplink&page=0"), asked)
        assertEquals(1, search.list.state.value.pages.size)

        search.search("uplink ")
        phone.settle()
        assertEquals(1, asked.size)
        search.search(" ")
        assertEquals("", search.query.value)
        assertTrue(search.list.state.value.pages.isEmpty())
    }

    @Test
    fun homeIsWhatTheServerSaysAndFollowsIt() = runTest {
        host.homeDashboard = """{"id":"d-1","path":"/dashboard/d-1","title":"Uplinks","type":"authored"}"""
        val phone = signedInPhone()
        val first = see<DashboardScreen>(phone, Tab.HOME)
        assertEquals(Feature.HOME_DASHBOARD, first.feature)
        assertEquals("d-1", first.state.value.open?.dashboard?.id)

        // The same answer leaves the screen as it is.
        phone.app.refresh()
        phone.settle()
        assertTrue(phone.path(Tab.HOME).single() === first)

        host.homeDashboard = """{"id":"map","path":"/dashboards/map","title":"Site map","type":"package"}"""
        phone.app.refresh()
        phone.settle()
        val link = (phone.path(Tab.HOME).single() as FavoritesScreen).link
        assertEquals("Site map", link?.title)
        val address = checkNotNull(phone.state.installation).address
        assertEquals("https://host01.example.com/dashboards/map", link?.page?.on(address))

        host.homeDashboard = "null"
        host.features = """{"id":"dashboards","available":false,"reason":"permission_required"}"""
        phone.app.refresh()
        phone.settle()
        assertNull((phone.path(Tab.HOME).single() as NoDashboardsScreen).availability)
    }

    @Test
    fun anEndedSessionOnAnyScreenLeadsToSignIn() = runTest {
        val phone = signedInPhone()
        val root = phone.path(Tab.DASHBOARDS).single()
        host.endSessions()
        launch { root.whileShown() }
        assertEquals(SignInNotice.SESSION_ENDED, (phone.settle() as AppState.SignIn).notice)
    }

    @Test
    fun aDashboardThatCouldNotBeOpenedCanBeTriedAgain() = runTest {
        val phone = signedInPhone()
        val root = see<FolderScreen>(phone, Tab.DASHBOARDS)
        phone.screens.open(Tab.DASHBOARDS, root.view().entry("d-1"))
        host.dashboards = { _, _ -> host.json(404, "{}") }
        val screen = see<DashboardScreen>(phone, Tab.DASHBOARDS)
        assertTrue(screen.state.value.failure is ApiException.NotFound)
        assertEquals("Dashboard d-1", screen.state.value.title)
        host.dashboards = ::answer
        screen.load()
        phone.settle()
        assertNull(screen.state.value.failure)
        assertEquals("d-1", screen.state.value.open?.dashboard?.id)
    }
}
