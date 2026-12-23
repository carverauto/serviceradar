package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Cell
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.srqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import java.math.BigDecimal
import java.time.DateTimeException
import java.time.Instant
import java.time.OffsetDateTime
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

// Each reader returns null for a value that is missing, null, empty or of another kind.

fun SrqlRow.text(name: String): String? = this[name]?.let(::plain)

private fun plain(cell: Cell): String? = when (cell) {
    is Cell.Text -> cell.value.ifEmpty { null }

    // The server writes a whole number of some types as "40.0".
    is Cell.Number -> cell.text.removeSuffix(".0")

    is Cell.Bool -> if (cell.value) "Yes" else "No"

    is Cell.Nested, Cell.Empty -> null
}

/** Also for a number that came as text, as exact ones do. */
internal fun SrqlRow.number(name: String): Double? = when (val cell = this[name]) {
    is Cell.Number -> cell.value
    is Cell.Text -> cell.value.toDoubleOrNull()
    else -> null
}?.takeIf { it.isFinite() }

/** For counters and times that a Double cannot hold. */
internal fun SrqlRow.long(name: String): Long? {
    val text = when (val cell = this[name]) {
        is Cell.Number -> cell.text
        is Cell.Text -> cell.value
        else -> null
    }
    return text?.toLongOrNull() ?: text?.let(::wholeNumber)
}

/** A huge exponent would make a number with as many digits. */
private fun wholeNumber(text: String): Long? = try {
    BigDecimal(text).takeIf { it.precision() - it.scale() in 0..MAX_DIGITS && it.scale() <= MAX_DIGITS }?.toLong()
} catch (_: NumberFormatException) {
    null
}

/** Any number of so many digits fits into a Long. */
private const val MAX_DIGITS = 18

internal fun SrqlRow.isTrue(name: String): Boolean = flag(name) == true

internal fun SrqlRow.isFalse(name: String): Boolean = flag(name) == false

private fun SrqlRow.flag(name: String): Boolean? = when (val cell = this[name]) {
    is Cell.Bool -> cell.value
    is Cell.Text -> cell.value.toBooleanStrictOrNull()
    else -> null
}

internal fun SrqlRow.nested(name: String): SrqlRow =
    ((this[name] as? Cell.Nested)?.value as? JsonObject)?.let(::srqlRow).orEmpty()

/** The fields of a row that the server sends as the one column "payload", such as the counts of a summary. */
internal fun SrqlRow.unpacked(): SrqlRow = nested("payload").ifEmpty { this }

internal fun SrqlRow.instant(name: String): Instant? = text(name)?.let(::parsedInstant)

private fun parsedInstant(text: String): Instant? = try {
    OffsetDateTime.parse(text).toInstant()
} catch (_: DateTimeException) {
    null
}

internal fun SrqlRow.time(name: String, formats: Formats): String? = text(name)?.let(formats::dateTime)

/** The entries of a list as one line. */
internal fun SrqlRow.joined(name: String): String? {
    val cell = this[name]
    val items = (cell as? Cell.Nested)?.value as? JsonArray ?: return text(name)
    return items.mapNotNull { plain(srqlRow(JsonObject(mapOf(name to it))).getValue(name)) }
        .joinToString(", ").ifEmpty { null }
}

/** Also an object or a list, as JSON whose names are in alphabetical order. An empty one says nothing. */
internal fun SrqlRow.document(name: String): String? {
    val nested = (this[name] as? Cell.Nested)?.value ?: return text(name)
    return if (nested == JsonObject(emptyMap()) || nested == JsonArray(emptyList())) null else sorted(nested).toString()
}

private fun sorted(element: JsonElement): JsonElement = when (element) {
    is JsonObject -> JsonObject(element.entries.sortedBy { it.key }.associate { it.key to sorted(it.value) })
    is JsonArray -> JsonArray(element.map(::sorted))
    is JsonPrimitive -> element
}
