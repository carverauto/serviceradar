package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.INSTALLATION
import com.serviceradar.mobile.core.map.MapCamera
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DashboardTest {
    @Test
    fun decodesTheDefinition() {
        val dashboard = Dashboard.decode(Documents.read("dashboard"))
        assertEquals("Folder overview", dashboard.title)
        assertEquals("One page for each building", dashboard.description)
        assertEquals(listOf("SITE01", "Building 1"), dashboard.folder?.path?.map { it.title })
        assertEquals(
            "https://host01.example.com/dashboard/${dashboard.id}?folder=${dashboard.folder?.id}",
            dashboard.webPath?.on(INSTALLATION),
        )

        val (site, limit) = dashboard.variables
        assertEquals(listOf("SITE01", "SITE02"), site.options)
        assertEquals("SITE01", site.defaultValue)
        assertEquals(VariableType.STRING, site.type)
        assertEquals("Rows", limit.label)
        assertEquals(VariableType.INTEGER, limit.type)

        val traffic = dashboard.panels.first()
        assertEquals("line", traffic.type)
        assertEquals(PanelLayout(0, 4, 12, 6), traffic.layout)
        assertEquals(60, traffic.refreshSeconds)
    }

    @Test
    fun theFirstOfTwoVariablesWithOneNameCounts() {
        val body = Documents.read("dashboard").decodeToString().replace("\"name\": \"limit\"", "\"name\": \"site\"")
        assertEquals(listOf("Site"), Dashboard.decode(body.toByteArray()).variables.map { it.label })
    }

    @Test
    fun aNewerPanelTypeKeepsItsName() {
        val cameras = Dashboard.decode(Documents.read("dashboard")).panels.last()
        assertEquals("camera_grid", cameras.type)
        assertNull(cameras.refreshSeconds)
    }

    @Test
    fun aPackageCanHaveAMapWithTiles() {
        val basemap = checkNotNull(Dashboard.decode(Documents.read("dashboard_package")).basemap)
        assertEquals("Example Maps", basemap.attribution)
        assertEquals("https://tiles.example.com/dark/{z}/{x}/{y}.png", basemap.tiles(isDark = true))
        assertEquals("https://tiles.example.com/light/{z}/{x}/{y}.png", basemap.tiles(isDark = false))
        assertNull(Dashboard.decode(Documents.read("dashboard")).basemap)

        val map = PanelResult.decode(Documents.read("panel_map")).data as MapData
        assertEquals(MapCamera(10.5, 50.0, 4.0), map.camera)
        assertEquals(listOf("links", "sites"), map.drawable.map { it.id })
        assertEquals(MapData.Layer.Unsupported("heat", "added_later"), map.layers[1])
    }
}
