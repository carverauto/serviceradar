package com.serviceradar.mobile.core

import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.intOrNull

/** Returns null when [body] is not a JSON object. */
internal fun parseObject(body: ByteArray): JsonObject? =
    try {
        Json.parseToJsonElement(body.decodeToString()) as? JsonObject
    } catch (_: SerializationException) {
        null
    }

// Each reader returns null when the field is missing or has another type.

internal fun JsonObject.string(name: String): String? =
    (this[name] as? JsonPrimitive)?.takeIf { it.isString }?.content

internal fun JsonObject.int(name: String): Int? =
    (this[name] as? JsonPrimitive)?.takeIf { !it.isString }?.intOrNull

internal fun JsonObject.boolean(name: String): Boolean? =
    (this[name] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull
