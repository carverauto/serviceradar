package com.serviceradar.mobile.dashboards

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Every well-formed document decodes as a whole. The start of its name tells what it is. */
class ContractDocumentsTest {
    @Test
    fun noDocumentLosesAnEntry() {
        assertTrue(Documents.all.isNotEmpty())
        for ((name, body) in Documents.all) {
            val json = Json.parseToJsonElement(body.decodeToString()) as JsonObject
            val lists = (json["data"] as? JsonObject ?: json).filterValues { it is JsonArray }
            val expected = lists.mapValues { (it.value as JsonArray).size }
            val sizes = sizes(name, body) ?: continue
            assertEquals(name, expected, sizes.filterKeys { it in expected })
        }
    }

    /** Null when the app does not know the kind of the data. */
    private fun sizes(name: String, body: ByteArray): Map<String, Int>? = when {
        name.startsWith("dashboards_folder") || name.startsWith("dashboards_root") -> with(FolderPage.decode(body)) {
            mapOf(
                "breadcrumbs" to breadcrumbs.size,
                "folders" to folders.size,
                "dashboards" to dashboards.size,
                "templates" to templates.size,
                "favorites" to favorites.size,
            )
        }

        name.startsWith("dashboards_search") -> with(SearchPage.decode(body)) {
            mapOf("folders" to folders.size, "dashboards" to dashboards.size)
        }

        name.startsWith("dashboard") -> with(Dashboard.decode(body)) {
            mapOf("variables" to variables.size, "panels" to panels.size)
        }

        name.startsWith("panel") -> sizes(PanelResult.decode(body))

        name.startsWith("srql") -> mapOf("results" to SrqlResult.decode(body).rows.size)

        else -> throw AssertionError("no decoder for $name")
    }

    private fun sizes(result: PanelResult): Map<String, Int>? = when (val data = result.data) {
        is PanelData.Value -> mapOf("trend" to (data.trend?.size ?: 0))
        is PanelData.Series -> mapOf("series" to data.series.size)
        is PanelData.Categories -> mapOf("items" to data.items.size)
        is PanelData.StatusList -> mapOf("items" to data.items.size)
        is PanelData.Table -> mapOf("columns" to data.columns.size, "rows" to data.rows.size)
        is PanelData.Pivot -> mapOf("columns" to data.columns.size, "rows" to data.rows.size)
        is MapData -> mapOf("layers" to data.layers.size)
        is PanelData.Unsupported -> null
        is PanelData.Gauge, is PanelData.Availability, null -> emptyMap()
    }
}
