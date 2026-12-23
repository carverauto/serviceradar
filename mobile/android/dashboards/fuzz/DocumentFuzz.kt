package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.core.map.MAX_MAP_ZOOM
import java.net.URI

/** Bytes are refused as a whole, or decode to something that is safe to open and to draw. */
object DocumentFuzz {
    private val installation = InstallationAddress.parse("host01.example.com:8443")

    @JvmStatic
    fun fuzzerTestOneInput(data: ByteArray) {
        orNull { FolderPage.decode(data) }?.let { page ->
            (page.dashboards + page.templates + page.favorites).forEach { checkPath(it.webPath) }
        }
        orNull { SearchPage.decode(data) }?.dashboards?.forEach { checkPath(it.webPath) }
        orNull { Dashboard.decode(data) }?.let { dashboard ->
            checkPath(dashboard.webPath)
            check(dashboard.panels.distinctBy { it.id } == dashboard.panels)
            check(dashboard.panels.all { (it.refreshSeconds ?: 0) <= Panel.MAX_REFRESH_SECONDS })
            val basemap = dashboard.basemap
            check(basemap == null || basemap.tiles(isDark = true).startsWith("https://"))
            check(basemap == null || basemap.attribution.isNotBlank())
            check(dashboard.panels.phoneRows().sumOf { it.size } == dashboard.panels.size)
            val grid = dashboard.panels.tabletGrid().map { it.layout }
            check(grid.size == dashboard.panels.size)
            check(grid.all { it.x >= 0 && it.y >= 0 && it.x + it.width <= PanelLayout.COLUMNS })
        }
        orNull { PanelResult.decode(data) }?.data?.let(::checkData)
    }

    private fun checkPath(path: WebPath?) {
        val uri = URI(path?.on(installation) ?: return)
        check(uri.scheme == "https" && uri.rawAuthority == "host01.example.com:8443") { uri }
    }

    private fun checkData(data: PanelData) = when (data) {
        is PanelData.Value -> check((data.trend.orEmpty().map { it.value } + data.value).all(::canBeDrawn))

        is PanelData.Gauge -> check(canBeDrawn(data.fraction))

        is PanelData.Availability -> check(canBeDrawn(data.ratio))

        is PanelData.Series -> check(data.series.all { line -> line.points.all { canBeDrawn(it.value) } })

        is PanelData.Categories -> check(data.items.all { canBeDrawn(it.value) })

        is PanelData.Table -> check(data.rows.all { it.size == data.columns.size })

        is PanelData.Pivot -> check(data.rows.all { it.cells.size == data.columns.size })

        is MapData -> {
            val camera = data.camera
            check(camera == null || (camera.latitude in -90.0..90.0 && camera.longitude in -180.0..180.0))
            check(camera == null || camera.zoom in 0.0..MAX_MAP_ZOOM)
            check(data.layers.size <= MapData.MAX_LAYERS && data.layers.distinctBy { it.id } == data.layers)
        }

        is PanelData.StatusList, is PanelData.Unsupported -> Unit
    }

    private fun canBeDrawn(value: Double?) = value == null || value.isFinite()

    private fun <T> orNull(decode: () -> T): T? = try {
        decode()
    } catch (_: ApiException.Unexpected) {
        null
    }
}
