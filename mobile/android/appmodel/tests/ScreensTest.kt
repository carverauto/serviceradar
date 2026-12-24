package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.screens.CatalogView
import com.serviceradar.mobile.appmodel.screens.DashboardScreen
import com.serviceradar.mobile.appmodel.screens.FavoritesScreen
import com.serviceradar.mobile.appmodel.screens.FolderScreen
import com.serviceradar.mobile.appmodel.screens.NoDashboardsScreen
import com.serviceradar.mobile.appmodel.screens.PanelRow
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.appmodel.screens.SearchScreen
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.dashboards.DashboardEntry
import com.serviceradar.mobile.dashboards.DashboardType
import com.serviceradar.mobile.dashboards.view.MapLink
import com.serviceradar.mobile.dashboards.view.RowView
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

    /** The panels of every dashboard. The server has no data for them. */
    private var panels = listOf<String>()

    private fun entry(id: String, type: String = "authored", native: Boolean = false) =
        """{"type":"$type","native":$native,"id":"$id","title":"Dashboard $id","description":null,"favorite":${id in favorites},
            "template":false,"folder_id":null,"path":[],"web_path":"/dashboard/$id"}"""

    private fun answer(path: String, request: HttpRequest): HttpResponse {
        asked += path
        // "d-3" is a package without a mobile view.
        if ("/panels/" in path || path == "/package/d-3") return host.json(404, "{}")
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

        path.startsWith("/authored/") || path.startsWith("/package/") -> {
            val id = path.substringAfterLast("/").substringBefore("?")
            val panels = panels.joinToString {
                """{"id":"$it","title":"","type":"stat","layout":{},"refresh_seconds":0}"""
            }
            """{"id":"$id","title":"Dashboard $id","description":null,"favorite":${id in favorites},"template":false,
                "web_path":"/dashboard/$id","folder":null,"variables":[],"panels":[$panels]}"""
        }

        path.startsWith("/search") -> """{"folders":[],"dashboards":[${entry("d-2")}],"next_page":null}"""

        else -> {
            val folder = Regex("folder=([^&]*)").find(path)?.groupValues?.get(1)
            """{"folder":${folder?.let { "{\"id\":\"$it\",\"title\":\"$it\"}" }},"breadcrumbs":[],
                "folders":[{"id":"f-1","title":"SITE01","path":[]}],
                "dashboards":[${entry("d-1")},${entry("d-2")},${entry("d-3", "package")},
                ${entry("d-4", "package", native = true)}],"templates":[],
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
    fun aPackageWithAMobileViewIsADashboardOfItsOwnType() = runTest {
        val phone = signedInPhone()
        val screens = phone.screens
        val root = see<FolderScreen>(phone, Tab.DASHBOARDS)
        screens.open(Tab.DASHBOARDS, root.view().entry("d-4"))
        val shown = see<DashboardScreen>(phone, Tab.DASHBOARDS)
        assertEquals("/package/d-4", asked.last())
        val address = checkNotNull(phone.state.installation).address
        assertEquals("https://host01.example.com/dashboard/d-4", shown.state.value.fullDashboard?.on(address))
        screens.setFavorite(DashboardType.PACKAGE, "d-4", true)
        phone.settle()
        assertEquals(true, shown.state.value.isFavorite)

        // A row of a map can lead to an authored dashboard with any ID.
        screens.open(Tab.DASHBOARDS, MapLink.OfDashboard(DashboardType.AUTHORED, "d-4"), "SITE01")
        assertEquals("SITE01", (phone.path(Tab.DASHBOARDS).last() as DashboardScreen).state.value.title)
        val authored = see<DashboardScreen>(phone, Tab.DASHBOARDS)
        assertEquals("/authored/d-4", asked.last())
        assertNull(authored.state.value.fullDashboard)

        // Or to a package that only the browser can show.
        screens.open(Tab.DASHBOARDS, MapLink.OfDashboard(DashboardType.PACKAGE, "d-3"), "SITE02")
        val unknown = see<DashboardScreen>(phone, Tab.DASHBOARDS).state.value
        assertTrue(unknown.failure is ApiException.NotFound)
        assertEquals("https://host01.example.com/dashboards/d-3", unknown.fullDashboard?.on(address))
    }

    @Test
    fun aDashboardThatWasChangedIsLoadedAgain() = runTest {
        panels = listOf("p-1")
        val phone = signedInPhone()
        val root = see<FolderScreen>(phone, Tab.DASHBOARDS)
        asked.clear()
        phone.screens.open(Tab.DASHBOARDS, root.view().entry("d-1"))
        val screen = see<DashboardScreen>(phone, Tab.DASHBOARDS)
        phone.settle()
        val before = screen.state.value.open
        // The definition is the same, so asking for it once more is enough.
        assertEquals(listOf("/authored/d-1", "/authored/d-1/panels/p-1/data", "/authored/d-1"), asked)

        panels = listOf("p-2")
        checkNotNull(before).reload()
        phone.settle()
        see<DashboardScreen>(phone, Tab.DASHBOARDS)
        val after = checkNotNull(screen.state.value.open)
        assertEquals(setOf("p-2"), after.state.value.panels.keys)
        phone.settle()
        assertTrue("the new panel is loaded", "/authored/d-1/panels/p-2/data" in asked)

        // What is on the screen stays while the server cannot be asked.
        host.isReachable = false
        after.reload()
        phone.settle()
        assertTrue(screen.state.value.open === after)
        host.isReachable = true
        host.dashboards = { _, _ -> host.json(404, "{}") }
        after.reload()
        phone.settle()
        assertNull(screen.state.value.open)
        assertTrue(screen.state.value.failure is ApiException.NotFound)
    }

    /** A panel can have other rows after that, and a map has none until it is loaded again. */
    @Test
    fun anOpenRowIsStillOpenAfterTheAppWasLocked() = runTest {
        panels = listOf("p-1")
        val phone = signedInPhone()
        phone.app.lock.change(LockDelay.AT_ONCE)
        phone.settle()
        val root = see<FolderScreen>(phone, Tab.DASHBOARDS)
        phone.screens.open(Tab.DASHBOARDS, root.view().entry("d-1"))
        val row = PanelRow("p-1", RowView("SITE01"), MapLink.Device("device-1"))
        see<DashboardScreen>(phone, Tab.DASHBOARDS).details.open(row)

        phone.app.leftScreen()
        phone.comeBackAfter(0)
        assertEquals(AppLock.State.LOCKED, phone.app.lock.state.value)
        // The lock screen takes the place of the dashboard.
        phone.path(Tab.DASHBOARDS).last().left()
        phone.app.lock.unlock()
        phone.settle()

        val details = see<DashboardScreen>(phone, Tab.DASHBOARDS).details
        assertEquals(row, details.state.value)
        details.close()
        assertNull(details.state.value)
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

        host.homeDashboard = """{"id":"d-4","path":"/dashboards/d-4","title":"Site map","type":"package"}"""
        phone.app.refresh()
        phone.settle()
        val map = see<DashboardScreen>(phone, Tab.HOME)
        assertEquals("d-4", map.state.value.open?.dashboard?.id)
        assertEquals(Feature.HOME_DASHBOARD, map.feature)
        // A row of the map leads to the map itself.
        phone.screens.open(Tab.HOME, MapLink.OfDashboard(DashboardType.PACKAGE, "d-4"), "SITE01")
        assertTrue(phone.path(Tab.HOME).single() === map)

        // Only the browser can show this one, which the app learns when it asks.
        host.homeDashboard = """{"id":"d-3","path":"/dashboards/d-3","title":"Old map","type":"package"}"""
        phone.app.refresh()
        phone.settle()
        see<DashboardScreen>(phone, Tab.HOME)
        val link = (phone.path(Tab.HOME).single() as FavoritesScreen).link
        assertEquals("Old map", link?.title)
        val address = checkNotNull(phone.state.installation).address
        assertEquals("https://host01.example.com/dashboards/d-3", link?.page?.on(address))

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
    fun theDashboardsCloseWhileTheUserMayNotSeeThem() = runTest {
        val phone = signedInPhone()
        val root = phone.path(Tab.DASHBOARDS).single()
        phone.screens.openFolder(Tab.DASHBOARDS, "f-1", "SITE01")
        host.features = """{"id":"dashboards","available":false,"reason":"permission_required"}"""
        phone.app.refresh()
        phone.settle()
        val path = phone.path(Tab.DASHBOARDS)
        assertTrue(path.single() is FolderScreen && path.single() !== root)
    }

    @Test
    fun aRefreshThatIsUnderWayIsNotStartedAgain() = runTest {
        val phone = signedInPhone()
        fun bootstraps() = host.paths.count { it == "/api/mobile/v1/bootstrap" }
        val before = bootstraps()
        phone.app.refresh()
        // The server has the request, and its answer is on the way back.
        testScheduler.advanceTimeBy(FakeInternet.ONE_WAY_MILLIS * 3 / 2)
        // Another panel learns at the same time that the session ended.
        phone.app.refresh()
        phone.settle()
        assertEquals(before + 1, bootstraps())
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
