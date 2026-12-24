package com.serviceradar.mobile.core

import java.io.File
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.double
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The files in contracts/mobile/arrow are written by the server's encoder. */
class ArrowFixturesTest {
    @Test
    fun readsWhatTheServerWrites() {
        val files = File(System.getProperty("arrow.files")).parentFile.listFiles { file -> file.extension == "arrow" }
        assertTrue("no files", !files.isNullOrEmpty())
        for (file in files!!) check(file, File(file.path.removeSuffix("arrow") + "json"))
    }

    private fun check(file: File, description: File) {
        val expected = Json.parseToJsonElement(description.readText()).jsonObject
        val columns = expected.getValue("columns").jsonArray.map { it.jsonObject }
        val names = columns.map { it.getValue("name").jsonPrimitive.content }
        val types = columns.map { it.getValue("type").jsonPrimitive.content }
        val rows = expected.getValue("rows").jsonArray.map { it.jsonArray }

        val table = ArrowTable.decode(file.readBytes())
        assertEquals(file.name, names, table.columns.keys.toList())
        assertEquals(file.name, types, table.columns.values.map(::typeName))
        assertEquals(file.name, rows.size, table.rowCount)
        val cells = table.cells()
        for ((index, name) in names.withIndex()) {
            assertEquals("$name in ${file.name}", rows.map { value(it, index, types[index]) }, cells[name])
        }
    }

    private fun typeName(column: ArrowColumn): String = when (column) {
        is ArrowColumn.Bool -> "Boolean"
        is ArrowColumn.Int64 -> "Int64"
        is ArrowColumn.Float64 -> "Float64"
        is ArrowColumn.Utf8 -> "Utf8"
    }

    private fun value(row: JsonArray, index: Int, type: String): Any? {
        val cell: JsonPrimitive = row[index].jsonPrimitive
        return when {
            cell is JsonNull -> null
            type == "Boolean" -> cell.boolean
            type == "Int64" -> cell.long
            type == "Float64" -> cell.double
            else -> cell.content
        }
    }
}
