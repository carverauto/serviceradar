package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.boolean
import com.serviceradar.mobile.core.parseObject
import com.serviceradar.mobile.core.string
import java.time.DateTimeException
import java.time.Instant
import java.time.OffsetDateTime
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** A required field is missing or has another type. Never leaves this package. */
internal class MalformedException : Exception()

internal fun malformed(): Nothing = throw MalformedException()

/** @throws ApiException.Unexpected when [body] is not the document that [decode] reads. */
internal fun <T> decodeDocument(body: ByteArray, decode: (JsonObject) -> T): T = try {
    decode(parseObject(body) ?: malformed())
} catch (e: MalformedException) {
    throw ApiException.Unexpected(null, e)
}

/** The entries [decode] can read. A malformed one does not spoil the others. */
internal fun <T> Iterable<JsonElement>.decodeEach(decode: (JsonElement) -> T): List<T> = mapNotNull { entry ->
    try {
        decode(entry)
    } catch (_: MalformedException) {
        null
    }
}

internal fun <T> JsonObject.objects(name: String, decode: (JsonObject) -> T): List<T> =
    array(name).decodeEach { decode(it as? JsonObject ?: malformed()) }

internal fun JsonObject.array(name: String): JsonArray = this[name] as? JsonArray ?: malformed()

internal fun JsonObject.nested(name: String): JsonObject = this[name] as? JsonObject ?: malformed()

internal fun JsonObject.nestedOrNull(name: String): JsonObject? = if (this[name] is JsonNull) null else nested(name)

internal fun JsonObject.text(name: String): String = string(name) ?: malformed()

internal fun JsonObject.id(name: String): String = text(name).ifEmpty { malformed() }

internal fun JsonObject.flag(name: String): Boolean = boolean(name) ?: malformed()

internal fun plainText(element: JsonElement): String =
    (element as? JsonPrimitive)?.takeIf { it.isString }?.content ?: malformed()

/** The value whose name is [code] in upper case. */
internal inline fun <reified E : Enum<E>> enumOrNull(code: String): E? =
    enumValues<E>().find { it.name.lowercase() == code }

internal fun parseTime(text: String): Instant = try {
    OffsetDateTime.parse(text).toInstant()
} catch (_: DateTimeException) {
    malformed()
}
