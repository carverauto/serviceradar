package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.boolean
import com.serviceradar.mobile.core.int
import com.serviceradar.mobile.core.string
import kotlinx.serialization.json.JsonObject

/** A folder in a path. */
data class FolderLink(val id: String, val title: String) {
    internal companion object {
        fun decode(entry: JsonObject) = FolderLink(entry.id("id"), entry.text("title"))
    }
}

/** A folder in a list. [path] starts at the root. */
data class Folder(val id: String, val title: String, val path: List<FolderLink>) {
    internal companion object {
        fun decode(entry: JsonObject) =
            Folder(entry.id("id"), entry.text("title"), entry.objects("path", FolderLink::decode))
    }
}

enum class DashboardType {
    AUTHORED,

    /** Runs in the browser. The app shows one that also has a mobile view. */
    PACKAGE,
}

/** A dashboard in a list. */
class DashboardEntry private constructor(
    val type: DashboardType,
    val id: String,
    val title: String,
    val description: String?,
    val isFavorite: Boolean,
    val isTemplate: Boolean,
    /** Set on a template that is listed in a folder: open it at this folder. */
    val folderId: String?,
    val path: List<FolderLink>,
    /** Null when this app cannot open the address safely. */
    val webPath: WebPath?,
    private val isNative: Boolean,
) {
    /** Whether this app can show it. If not, the browser can. */
    val opensInApp: Boolean
        get() = type == DashboardType.AUTHORED || isNative

    internal fun withFavorite(isFavorite: Boolean) = DashboardEntry(
        type,
        id,
        title,
        description,
        isFavorite,
        isTemplate,
        folderId,
        path,
        webPath,
        isNative,
    )

    internal companion object {
        fun decode(entry: JsonObject) = DashboardEntry(
            type = enumOrNull(entry.text("type")) ?: malformed(),
            id = entry.id("id"),
            title = entry.text("title"),
            description = entry.string("description"),
            isFavorite = entry.flag("favorite"),
            isTemplate = entry.flag("template"),
            folderId = entry.string("folder_id"),
            path = entry.objects("path", FolderLink::decode),
            webPath = WebPath.parse(entry.text("web_path")),
            isNative = entry.boolean("native") == true,
        )
    }
}

private fun List<DashboardEntry>.withFavorite(type: DashboardType, id: String, isFavorite: Boolean) =
    map { if (it.type == type && it.id == id) it.withFavorite(isFavorite) else it }

/** One page of what a folder holds. */
class FolderPage private constructor(
    /** Null at the root. */
    val folder: FolderLink?,
    /** From the root to this folder. */
    val breadcrumbs: List<FolderLink>,
    val folders: List<Folder>,
    val dashboards: List<DashboardEntry>,
    val templates: List<DashboardEntry>,
    /** Only at the root. */
    val favorites: List<DashboardEntry>,
    override val next: Int?,
) : ResultPage<Int> {
    /** The page after the user changed a favorite. One that is new at the root comes with the next refresh. */
    fun withFavorite(type: DashboardType, id: String, isFavorite: Boolean) = FolderPage(
        folder,
        breadcrumbs,
        folders,
        dashboards.withFavorite(type, id, isFavorite),
        templates.withFavorite(type, id, isFavorite),
        favorites.withFavorite(type, id, isFavorite).filter { it.isFavorite },
        next,
    )

    companion object {
        /** @throws ApiException.Unexpected when [body] is not a folder. */
        fun decode(body: ByteArray): FolderPage = decodeDocument(body) { document ->
            FolderPage(
                folder = document.nestedOrNull("folder")?.let(FolderLink::decode),
                breadcrumbs = document.objects("breadcrumbs", FolderLink::decode),
                folders = document.objects("folders", Folder::decode),
                dashboards = document.objects("dashboards", DashboardEntry::decode),
                templates = document.objects("templates", DashboardEntry::decode),
                favorites = document.objects("favorites", DashboardEntry::decode),
                next = nextPage(document),
            )
        }
    }
}

/** One page of the folders and dashboards that match a search. */
class SearchPage private constructor(
    val folders: List<Folder>,
    val dashboards: List<DashboardEntry>,
    override val next: Int?,
) : ResultPage<Int> {
    fun withFavorite(type: DashboardType, id: String, isFavorite: Boolean) =
        SearchPage(folders, dashboards.withFavorite(type, id, isFavorite), next)

    companion object {
        /** @throws ApiException.Unexpected when [body] is not a search answer. */
        fun decode(body: ByteArray): SearchPage = decodeDocument(body) { document ->
            SearchPage(
                folders = document.objects("folders", Folder::decode),
                dashboards = document.objects("dashboards", DashboardEntry::decode),
                next = nextPage(document),
            )
        }
    }
}

/** Pages count from 0, so a page after this one is never 0 or less. */
private fun nextPage(document: JsonObject): Int? = document.int("next_page")?.takeIf { it > 0 }
