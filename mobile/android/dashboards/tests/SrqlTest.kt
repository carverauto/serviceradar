package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class SrqlTest {
    @Test
    fun rowsKeepEveryFieldAndColumnsTheirOrder() {
        val result = SrqlResult.decode(Documents.read("srql_rows"))
        assertEquals(listOf("device_id", "ip", "is_available", "octets", "metadata"), result.columns)
        assertEquals("cursor-2", result.next)
        assertEquals("Vulnerabilities have not been checked yet.", result.notice)
        assertEquals(
            mapOf(
                "uid" to Cell.Text("device-1"),
                "device_id" to Cell.Text("device-1"),
                "ip" to Cell.Text("192.0.2.10"),
                "is_available" to Cell.Bool(true),
                "octets" to Cell.Number("9007199254740993"),
                "metadata" to Cell.Nested(buildJsonObject { put("role", "edge") }),
            ),
            result.rows.first(),
        )
        assertEquals(1.5, (result.rows.last()["octets"] as Cell.Number).value, 0.0)
    }

    @Test
    fun oneColumnComesAsBareValuesOrAsRows() {
        val result = SrqlResult.decode(Documents.read("srql_one_column"))
        val nested = Cell.Nested(buildJsonObject { put("role", "edge") })
        assertEquals(
            listOf(Cell.Number("12"), Cell.Empty, nested, Cell.Number("7")),
            result.rows.map { it.getValue("count") },
        )
        assertNull(result.next)
    }

    @Test
    fun columnsComeFromTheRowsWithoutASchema() {
        val result = SrqlResult.decode(Documents.read("srql_no_schema"))
        assertEquals(listOf("id", "title", "url"), result.columns)
        assertThrows(ApiException.Unexpected::class.java) { SrqlResult.decode("{}".toByteArray()) }
    }

    @Test
    fun aMalformedOptionalBlockIsIgnored() {
        val blocks =
            listOf(
                """"schema":{"columns":7},"pagination":[]""",
                """"schema":7,"pagination":{"next_cursor":7}""",
                """"schema":{"columns":"id"},"pagination":{"next_cursor":""}""",
            )
        for (block in blocks) {
            val result = SrqlResult.decode("""{"results":[{"title":"Uplinks","id":"d-1"}],$block}""".toByteArray())
            assertEquals(block, listOf("id", "title"), result.columns)
            assertEquals(block, 1, result.rows.size)
            assertNull(block, result.next)
        }
        val repeated = """{"results":[],"schema":{"columns":["ip","id","ip"]}}"""
        assertEquals(listOf("ip", "id"), SrqlResult.decode(repeated.toByteArray()).columns)
    }

    @Test
    fun asksForAPageAndReportsARefusedQuery() = runTest {
        val sent = mutableListOf<HttpRequest>()
        val api =
            SrqlApi(
                signedInSession { request ->
                    sent += request
                    if (sent.size == 1) {
                        ok(Documents.read("srql_rows"))
                    } else {
                        HttpResponse(400, emptyMap(), """{"error":"starrocks_required"}""".toByteArray())
                    }
                },
            )
        api.query("in:devices", cursor = "cursor-1", limit = 2)
        assertEquals("https://host01.example.com/api/query", sent.single().url)
        val expected = mapOf("query" to "in:devices", "limit" to 2, "cursor" to "cursor-1")
        assertEquals(expected.mapValues { (_, value) -> primitive(value) }, sent.single().json.toMap())

        val failure = runCatching { api.query("in:flows") }.exceptionOrNull()
        assertEquals("starrocks_required", (failure as ApiException.Rejected).reason)
    }

    private fun primitive(value: Any) = if (value is Int) JsonPrimitive(value) else JsonPrimitive(value as String)
}
