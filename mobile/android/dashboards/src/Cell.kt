package com.serviceradar.mobile.dashboards

import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive

/** One value of a table row. */
sealed interface Cell {
    data object Empty : Cell

    data class Bool(val value: Boolean) : Cell

    /** [text] is the number as the server wrote it, because a Double cannot hold every counter. */
    data class Number(val text: String) : Cell {
        val value: Double
            get() = text.toDouble()
    }

    data class Text(val value: String) : Cell

    /** A nested object or array. */
    data class Nested(val value: JsonElement) : Cell

    companion object {
        private val NUMBER = Regex("""-?\d+(\.\d+)?([eE][+-]?\d+)?""")

        internal fun of(element: JsonElement): Cell = when {
            element is JsonNull -> Empty
            element !is JsonPrimitive -> Nested(element)
            element.isString -> Text(element.content)
            element.content == "true" -> Bool(true)
            element.content == "false" -> Bool(false)
            NUMBER.matches(element.content) -> Number(element.content)
            else -> Text(element.content)
        }
    }
}
