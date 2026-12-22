package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.ServerPath
import com.serviceradar.mobile.core.Session
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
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
 * The dashboards of one installation. Every call throws [ApiException].
 *
 * Answers are read on [decoding], because a large one would stop the screen on the main thread.
 */
class DashboardsApi(private val session: Session, private val decoding: CoroutineDispatcher = Dispatchers.Default) {
    /** Returns a page of a folder, or of the root when [folderId] is null. Pages count from 0. */
    suspend fun folder(folderId: String?, page: Int = 0): FolderPage =
        read(session.get(path(""), folderQuery(folderId) + ("page" to "$page")), FolderPage::decode)

    suspend fun search(text: String, page: Int = 0): SearchPage =
        read(session.get(path("/search"), mapOf("q" to text, "page" to "$page")), SearchPage::decode)

    /** Returns what the server recorded. */
    suspend fun setFavorite(type: DashboardType, id: String, favorite: Boolean): Boolean {
        val request =
            buildJsonObject {
                put("type", type.name.lowercase())
                put("id", id)
                put("favorite", favorite)
            }
        return decodeDocument(session.post(path("/favorite"), request)) { it.flag("favorite") }
    }

    /** Returns an authored dashboard as it is shown in [folderId]. */
    suspend fun dashboard(id: String, folderId: String?): Dashboard =
        read(session.get(path("/authored/${segment(id)}"), folderQuery(folderId)), Dashboard::decode)

    suspend fun panel(dashboardId: String, panelId: String, inputs: PanelInputs): PanelResult {
        val request =
            buildJsonObject {
                put("folder", inputs.folderId)
                putJsonObject("variables") { inputs.variables.forEach { (name, value) -> put(name, value) } }
                put("time", inputs.time?.code)
            }
        val path = path("/authored/${segment(dashboardId)}/panels/${segment(panelId)}/data")
        return read(session.post(path, request), PanelResult::decode)
    }

    private suspend fun <T> read(body: ByteArray, decode: (ByteArray) -> T): T = withContext(decoding) { decode(body) }

    private fun folderQuery(folderId: String?) = if (folderId == null) emptyMap() else mapOf("folder" to folderId)

    private fun path(rest: String): ServerPath = checkNotNull(ServerPath.parse("/api/mobile/v1/dashboards$rest"))

    /** An id from a link must not lead to another path. */
    private fun segment(id: String): String = if (SEGMENT.matches(id)) id else throw ApiException.NotFound()

    private companion object {
        val SEGMENT = Regex("[A-Za-z0-9_-]+")
    }
}
