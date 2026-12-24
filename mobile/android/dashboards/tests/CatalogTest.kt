package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.INSTALLATION
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class CatalogTest {
    private val site = FolderLink("11111111-1111-4111-8111-111111111111", "SITE01")
    private val building = FolderLink("22222222-2222-4222-8222-222222222222", "Building 1")

    @Test
    fun aFolderShowsWhereItIsAndWhatItHolds() {
        val page = FolderPage.decode(Documents.read("dashboards_folder"))
        assertEquals(building, page.folder)
        assertEquals(listOf(site, building), page.breadcrumbs)
        val floor = Folder("33333333-3333-4333-8333-333333333333", "Floor 2", listOf(site, building))
        assertEquals(listOf(floor), page.folders)
        assertEquals(1, page.next)

        val (uplinks, map) = page.dashboards
        assertEquals(DashboardType.AUTHORED, uplinks.type)
        assertEquals("Traffic of the uplinks", uplinks.description)
        assertEquals(listOf(site), uplinks.path)
        assertTrue(uplinks.isFavorite)
        assertEquals(DashboardType.PACKAGE, map.type)
        assertFalse(map.isFavorite)

        val template = page.templates.single()
        assertTrue(template.isTemplate)
        assertEquals(building.id, template.folderId)
    }

    @Test
    fun theRootHasNoFolderAndTheLastPageNoNext() {
        val page = FolderPage.decode(Documents.read("dashboards_root"))
        assertNull(page.folder)
        assertNull(page.next)
        assertEquals("Uplinks", page.favorites.single().title)
    }

    @Test
    fun aMalformedEntryDoesNotHideTheOthers() {
        val good = """{"type":"authored","id":"d-1","title":"Good","favorite":false,"template":false,
            "folder_id":null,"path":[7,{"id":"f-1","title":"SITE01"}],"web_path":"/dashboard/d-1","added_later":1}"""
        val others =
            listOf(
                "7",
                good.replace("\"d-1\"", "7"),
                good.replace("authored", "added_later"),
                good.replace("\"favorite\":false,", ""),
            )
        val page = SearchPage.decode(
            """{"folders":[],"dashboards":[${(others + good).joinToString()}],"next_page":null}""".toByteArray(),
        )
        assertEquals(listOf("Good"), page.dashboards.map { it.title })
        assertEquals(listOf(FolderLink("f-1", "SITE01")), page.dashboards.single().path)
    }

    @Test
    fun otherDocumentsAreRefused() {
        for (json in listOf("", "[]", "{}", """{"folders":{},"dashboards":[]}""")) {
            assertThrows(json, ApiException.Unexpected::class.java) { SearchPage.decode(json.toByteArray()) }
        }
    }

    @Test
    fun aWebPathStaysOnTheInstallation() {
        val page = "https://host01.example.com/dashboard/d-1?folder=f-1"
        assertEquals(page, WebPath.parse("/dashboard/d-1?folder=f-1")?.on(INSTALLATION))
        val escaped = "/dashboard/d-1?site=Building%201%2FHall"
        assertEquals("https://host01.example.com$escaped", WebPath.parse(escaped)?.on(INSTALLATION))
        val others =
            listOf(
                "/dash%2Fboard",
                "/d?a=%2",
                "",
                "//other.example.net/",
                "https://other.example.net/",
                "?folder=f-1",
                "/d?a=b#c",
                "/d?a b",
            )
        others.forEach { assertNull(it, WebPath.parse(it)) }
    }

    @Test
    fun onlyAPackageWithAMobileViewOpensInTheApp() {
        fun opens(type: String, native: String): Boolean {
            val entry = """{"type":"$type","id":"p","title":"","favorite":false,"template":false,"folder_id":null,
                "path":[],"web_path":"/dashboards/p"$native}"""
            val page = """{"folders":[],"dashboards":[$entry],"next_page":null}"""
            return SearchPage.decode(page.toByteArray()).dashboards.single().opensInApp
        }
        assertTrue(opens("package", ""","native":true"""))
        assertFalse(opens("package", ""","native":false"""))
        // An older server does not say it.
        assertFalse(opens("package", ""))
        assertTrue(opens("authored", ""))
    }
}
