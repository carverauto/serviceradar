package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.int
import com.serviceradar.mobile.core.string
import kotlinx.serialization.json.JsonObject

/** A type this app does not know is edited as [STRING]. */
enum class VariableType { STRING, INTEGER, NUMBER, BOOLEAN }

data class DashboardVariable(
    val name: String,
    val label: String,
    val type: VariableType,
    /** The values to choose from. Empty when any value is allowed. */
    val options: List<String>,
    val defaultValue: String,
) {
    internal companion object {
        fun decode(entry: JsonObject) = DashboardVariable(
            name = entry.id("name"),
            label = entry.text("label"),
            type = enumOrNull(entry.text("type")) ?: VariableType.STRING,
            options = entry.array("options").decodeEach(::plainText),
            defaultValue = entry.text("default"),
        )
    }
}

data class Panel(
    val id: String,
    val title: String,
    /** The server's name for the type, which can be newer than this app. The kind of the data says what to draw. */
    val type: String,
    val layout: PanelLayout,
    /** Null when the panel does not refresh by itself. */
    val refreshSeconds: Int?,
) {
    /** Shows one small value, so two of these fit side by side on a phone. */
    val isValue: Boolean
        get() = type == "stat" || type == "count"

    internal val isMap: Boolean
        get() = type == "map"

    internal companion object {
        fun decode(entry: JsonObject) = Panel(
            id = entry.id("id"),
            title = entry.text("title"),
            type = entry.text("type"),
            layout = PanelLayout.decode(entry.nested("layout")),
            refreshSeconds = entry.int("refresh_seconds")?.takeIf { it > 0 },
        )
    }
}

/** Where a dashboard is shown. [path] starts at the root. */
data class DashboardFolder(val id: String, val path: List<FolderLink>) {
    internal companion object {
        fun decode(entry: JsonObject) = DashboardFolder(entry.id("id"), entry.objects("path", FolderLink::decode))
    }
}

/** Pictures of a map to draw below the layers of a map panel. The addresses have `{z}`, `{x}` and `{y}` for a tile. */
data class Basemap(private val lightUrl: String, private val darkUrl: String, val attribution: String) {
    fun tiles(isDark: Boolean): String = if (isDark) darkUrl else lightUrl

    internal companion object {
        fun decode(basemap: JsonObject) =
            Basemap(basemap.text("light_url"), basemap.text("dark_url"), basemap.text("attribution"))
    }
}

/** The definition of an authored dashboard or of the mobile view of a package, without data. */
class Dashboard private constructor(
    val type: DashboardType,
    val id: String,
    val title: String,
    val description: String?,
    val isFavorite: Boolean,
    val isTemplate: Boolean,
    /** Null when this app cannot open the address safely. */
    val webPath: WebPath?,
    val folder: DashboardFolder?,
    /** The first of each name. */
    val variables: List<DashboardVariable>,
    /** In stored order. [phoneRows] and [tabletGrid] arrange them. */
    val panels: List<Panel>,
    /** Null when maps have only the app's own outline. */
    val basemap: Basemap?,
) {
    /** Whether this shows the same as [other], apart from the title and the favorite mark. */
    fun hasSameContentAs(other: Dashboard): Boolean = content == other.content

    private val content: List<Any?>
        get() = listOf(description, folder, variables, panels, basemap)

    companion object {
        /**
         * The document does not say its [type].
         *
         * @throws ApiException.Unexpected when [body] is not a dashboard.
         */
        fun decode(body: ByteArray, type: DashboardType = DashboardType.AUTHORED): Dashboard = decodeDocument(body) {
            Dashboard(
                type = type,
                id = it.id("id"),
                title = it.text("title"),
                description = it.string("description"),
                isFavorite = it.flag("favorite"),
                isTemplate = it.flag("template"),
                webPath = WebPath.parse(it.text("web_path")),
                folder = it.nestedOrNull("folder")?.let(DashboardFolder::decode),
                variables = it.objects("variables", DashboardVariable::decode).distinctBy { it.name },
                panels = it.objects("panels", Panel::decode),
                basemap = (it["basemap"] as? JsonObject)?.let(Basemap::decode),
            )
        }
    }
}
