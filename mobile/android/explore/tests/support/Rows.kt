package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.SrqlResult
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.srqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import java.io.File
import java.time.Instant
import java.time.ZoneOffset
import java.util.Locale
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject

val FORMATS = Formats(ZoneOffset.UTC, Locale.US)

val NOW: Instant = Instant.parse("2026-06-12T12:00:00Z")

/** A row of an answer, written as JSON. */
fun row(json: String): SrqlRow = srqlRow(Json.parseToJsonElement(json).jsonObject)

/** An answer with these [rows], each written as JSON. */
fun answer(rows: List<String>, next: String? = null): String {
    val cursor = next?.let { "\"$it\"" }
    return """{"results":[${rows.joinToString()}],"pagination":{"next_cursor":$cursor}}"""
}

fun result(rows: List<String>, next: String? = null): SrqlResult = SrqlResult.decode(answer(rows, next).toByteArray())

/** The answer that the server's own test writes for the query [name]. */
fun contract(name: String): SrqlResult =
    SrqlResult.decode(File(checkNotNull(System.getenv("QUERIES"))).resolveSibling("query_$name.json").readBytes())
