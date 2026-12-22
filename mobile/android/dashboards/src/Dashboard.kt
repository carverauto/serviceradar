package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.int
import com.serviceradar.mobile.core.string
import kotlinx.serialization.json.JsonObject

/** A type this app does not know is edited as [STRING]. */
enum class VariableType { STRING, INTEGER, NUMBER, BOOLEAN }

class DashboardVariable private constructor(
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

/** The definition of an authored dashboard, without data. */
class Dashboard private constructor(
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
) {
    companion object {
        /** @throws ApiException.Unexpected when [body] is not a dashboard. */
        fun decode(body: ByteArray): Dashboard = decodeDocument(body) { document ->
            Dashboard(
                id = document.id("id"),
                title = document.text("title"),
                description = document.string("description"),
                isFavorite = document.flag("favorite"),
                isTemplate = document.flag("template"),
                webPath = WebPath.parse(document.text("web_path")),
                folder = document.nestedOrNull("folder")?.let(DashboardFolder::decode),
                variables = document.objects("variables", DashboardVariable::decode).distinctBy { it.name },
                panels = document.objects("panels", Panel::decode),
            )
        }
    }
}
