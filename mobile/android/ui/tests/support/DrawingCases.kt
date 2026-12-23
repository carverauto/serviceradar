package com.serviceradar.mobile.ui.drawing

import java.io.File
import java.time.Instant
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.double
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals

/** What both apps have to draw. */
val cases: JsonElement = Json.parseToJsonElement(File("design/drawings.json").readText())

operator fun JsonElement.get(name: String): JsonElement = jsonObject.getValue(name)

operator fun JsonElement.get(index: Int): JsonElement = jsonArray[index]

val JsonElement.list: List<JsonElement> get() = jsonArray
val JsonElement.text: String get() = jsonPrimitive.also { check(it.isString) }.content
val JsonElement.flag: Boolean get() = jsonPrimitive.boolean
val JsonElement.number: Double get() = jsonPrimitive.double
val JsonElement.int: Int get() = jsonPrimitive.int
val JsonElement.optional: JsonElement? get() = takeIf { it != JsonNull }

/** All numbers in it, in their order. */
val JsonElement.numbers: List<Double>
    get() = if (this is JsonPrimitive) listOf(number) else jsonArray.flatMap { it.numbers }

/** Minutes after the start of the day of the cases. */
val JsonElement.time: Instant get() = day.plusSeconds(int * 60L)
val JsonElement.steps: List<FailureStep> get() = list.map { FailureStep(it[0].time, it[1].int) }
val JsonElement.samples: List<Sample> get() = list.map { Sample(it[0].time, it[1].optional?.number) }

private val day = Instant.parse("2026-01-15T00:00:00Z")

/** "01:40", in UTC. */
fun clock(at: Instant): String {
    val minutes = (at.epochSecond - day.epochSecond) / 60
    return "%02d:%02d".format(minutes / 60, minutes % 60)
}

fun assertClose(expected: List<Double>, found: List<Float>) {
    val isClose =
        expected.size == found.size && expected.zip(found).all { (one, other) -> Math.abs(one - other) < 0.001 }
    if (!isClose) assertEquals(expected, found)
}

val List<Place>.numbers: List<Float> get() = flatMap { listOf(it.x, it.y) }
