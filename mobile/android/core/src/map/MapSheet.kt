package com.serviceradar.mobile.core.map

import com.serviceradar.mobile.core.string
import kotlinx.serialization.json.JsonObject

/** What a tap on a row of a layer shows. */
data class MapSheet(
    val titleField: String?,
    val fields: List<String>,
    /** Null also for a type this app does not know. */
    val link: Link?,
) {
    /** Where the row leads. [field] holds the ID. */
    data class Link(val type: MapLinkType, val field: String)

    internal companion object {
        fun parse(json: JsonObject) = MapSheet(
            titleField = json.string("title_field"),
            fields = json.strings("fields").orEmpty(),
            link = (json["link"] as? JsonObject)?.let(::link),
        )

        private fun link(json: JsonObject): Link? {
            val type = MapLinkType.entries.find { it.name.lowercase() == json.string("type") } ?: return null
            return Link(type, json.string("field") ?: return null)
        }
    }
}

enum class MapLinkType { DEVICE, ALERT, DASHBOARD }
