package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.ArrowTable
import com.serviceradar.mobile.core.ServerPath
import com.serviceradar.mobile.core.Session
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject

/** Replaces the time range of every query on a dashboard. */
enum class TimeRange(internal val code: String) {
    LAST_HOUR("last_1h"),
    LAST_6_HOURS("last_6h"),
    LAST_24_HOURS("last_24h"),
    LAST_7_DAYS("last_7d"),
    LAST_30_DAYS("last_30d"),
}

/** What the data of a panel depends on. */
data class PanelInputs(
    val folderId: String?,
    val variables: Map<String, String>,
    /** Null keeps the time range of each query. */
    val time: TimeRange?,
)

/**
 * The dashboards of one installation. Every call throws [ApiException], and calls [onSessionEnded]
 * before it throws [ApiException.SessionEnded].
 *
 * Answers are read on [decoding], because a large one would stop the screen on the main thread.
 */
class DashboardsApi(
    private val session: Session,
    private val decoding: CoroutineDispatcher = Dispatchers.Default,
    private val onSessionEnded: () -> Unit = {},
) {
    /** Returns a page of a folder, or of the root when [folderId] is null. Pages count from 0. */
    suspend fun folder(folderId: String?, page: Int = 0): FolderPage =
        get("", folderQuery(folderId) + ("page" to "$page"), FolderPage::decode)

    suspend fun search(text: String, page: Int = 0): SearchPage =
        get("/search", mapOf("q" to text, "page" to "$page"), SearchPage::decode)

    /** Returns what the server recorded. */
    suspend fun setFavorite(type: DashboardType, id: String, favorite: Boolean): Boolean {
        val request =
            buildJsonObject {
                put("type", type.name.lowercase())
                put("id", id)
                put("favorite", favorite)
            }
        return post("/favorite", request) { body -> decodeDocument(body) { it.flag("favorite") } }
    }

    /** Returns an authored dashboard as it is shown in [folderId], or a package that opens in the app. */
    suspend fun dashboard(id: String, folderId: String?, type: DashboardType = DashboardType.AUTHORED): Dashboard =
        get(place(type, id), folderQuery(folderId)) { Dashboard.decode(it, type) }

    suspend fun panel(dashboard: Dashboard, panelId: String, inputs: PanelInputs): PanelResult =
        post("${place(dashboard, panelId)}/data", json(inputs), PanelResult::decode)

    /** Returns the rows of one layer of a map panel. */
    suspend fun layer(dashboard: Dashboard, panelId: String, layerId: String, inputs: PanelInputs): LayerResult {
        val path = path("${place(dashboard, panelId)}/layers/${segment(layerId)}/data")
        return read(LayerResult::decode) {
            session.postForFile(path, json(inputs), LayerResult.MEDIA_TYPE, ArrowTable.MAX_BYTES)
        }
    }

    private fun place(type: DashboardType, id: String) = "/${type.name.lowercase()}/${segment(id)}"

    private fun place(dashboard: Dashboard, panelId: String) =
        "${place(dashboard.type, dashboard.id)}/panels/${segment(panelId)}"

    private fun json(inputs: PanelInputs) = buildJsonObject {
        put("folder", inputs.folderId)
        putJsonObject("variables") { inputs.variables.forEach { (name, value) -> put(name, value) } }
        put("time", inputs.time?.code)
    }

    private suspend fun <T> get(rest: String, query: Map<String, String>, decode: (ByteArray) -> T): T =
        read(decode) { session.get(path(rest), query) }

    private suspend fun <T> post(rest: String, body: JsonObject, decode: (ByteArray) -> T): T =
        read(decode) { session.post(path(rest), body) }

    private suspend fun <A, T> read(decode: (A) -> T, request: suspend () -> A): T {
        val answer =
            try {
                request()
            } catch (e: ApiException.SessionEnded) {
                onSessionEnded()
                throw e
            }
        return withContext(decoding) { decode(answer) }
    }

    private fun folderQuery(folderId: String?) = if (folderId == null) emptyMap() else mapOf("folder" to folderId)

    private fun path(rest: String): ServerPath = checkNotNull(ServerPath.parse("/api/mobile/v1/dashboards$rest"))

    /** An id from a link must not lead to another path. */
    private fun segment(id: String): String = if (SEGMENT.matches(id)) id else throw ApiException.NotFound()

    private companion object {
        val SEGMENT = Regex("[A-Za-z0-9_-]+")
    }
}
