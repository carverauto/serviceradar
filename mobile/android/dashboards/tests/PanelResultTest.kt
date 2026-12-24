package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.PanelData.Table.Column
import com.serviceradar.mobile.dashboards.PanelData.Table.ColumnType
import java.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class PanelResultTest {
    private fun data(name: String) = PanelResult.decode(Documents.read("panel_$name")).data

    private fun decode(data: String) = PanelResult.decode(
        """{"panel_id":"p-1","generated_at":"2026-05-04T10:00:00Z","error":null,"data":$data}""".toByteArray(),
    ).data

    private fun at(time: String) = Instant.parse("2026-05-04T${time}Z")

    @Test
    fun decodesSingleValues() {
        val trend = listOf(Point(at("10:00:00"), 1500.0), Point(at("10:10:00"), null), Point(at("10:20:00"), 1532.5))
        val value = PanelData.Value(1532.5, "1.5 k", "bps", "Uplink", Severity.WARNING, trend)
        assertEquals(value, data("value"))
        assertEquals(PanelData.Gauge(75.0, 50.0, 100.0, "75 %", "%", "CPU", Severity.OK), data("gauge"))
        val availability = PanelData.Availability(0.995, 199.0, 200.0, "99.5 %", "Devices", Severity.CRITICAL)
        assertEquals(availability, data("availability"))
    }

    @Test
    fun decodesCharts() {
        val inbound = PanelData.Series.Line("in", listOf(Point(at("10:00:00"), 10.0), Point(at("10:01:00"), null)))
        val lines = listOf(inbound, PanelData.Series.Line("out", emptyList()))
        assertEquals(PanelData.Series(PanelData.Series.Style.AREA, "bps", lines, truncated = true), data("series"))
        val bars =
            listOf(
                PanelData.Categories.Item("host01.example.com", 12.0, "12", null),
                PanelData.Categories.Item("host02.example.com", null, "No data", Severity.UNKNOWN),
            )
        assertEquals(PanelData.Categories(null, bars, truncated = false), data("categories"))
    }

    @Test
    fun decodesLists() {
        val items =
            listOf(
                PanelData.StatusList.Item("host01.example.com", Severity.CRITICAL, "Down", "192.0.2.10"),
                PanelData.StatusList.Item("host02.example.com", null, "Not checked", null),
            )
        assertEquals(PanelData.StatusList(items, truncated = false), data("status_list"))
        val table =
            PanelData.Table(
                listOf(
                    Column("name", "Name", ColumnType.STRING),
                    Column("octets", "Octets", ColumnType.NUMBER),
                    Column("up", "Up", ColumnType.BOOLEAN),
                    Column("tags", "Tags", ColumnType.OBJECT),
                ),
                listOf(
                    // One more than the largest whole number a Double can hold.
                    listOf(
                        Cell.Text("host01.example.com"),
                        Cell.Number("9007199254740993"),
                        Cell.Bool(true),
                        Cell.Text("""{"role":"edge"}"""),
                    ),
                    listOf(Cell.Text("host02.example.com"), Cell.Empty, Cell.Bool(false), Cell.Empty),
                ),
                truncated = true,
            )
        assertEquals(table, data("table"))
        val rows =
            listOf(
                PanelData.Pivot.Row("SITE01", listOf(Cell.Number("40"), Cell.Number("2"))),
                PanelData.Pivot.Row("SITE02", listOf(Cell.Empty, Cell.Text("n/a"))),
            )
        assertEquals(PanelData.Pivot("Site", listOf("up", "down"), rows, truncated = false), data("pivot"))
    }

    @Test
    fun aFailedQueryIsAnAnswer() {
        val result = PanelResult.decode(Documents.read("panel_error"))
        assertNull(result.data)
        assertEquals(PanelError(PanelError.Code.STARROCKS_REQUIRED, "Flows need StarRocks."), result.error)
        assertEquals(at("10:20:30"), result.generatedAt)
    }

    @Test
    fun whatIsNewerThanTheAppStillDecodes() {
        assertEquals(PanelData.Unsupported("sankey"), data("unsupported"))
        val item = """{"label":"a","status":"on_fire","status_text":"On fire","detail":null}"""
        val list = decode("""{"kind":"status_list","items":[$item],"truncated":false}""") as PanelData.StatusList
        assertEquals(Severity.UNKNOWN, list.items.single().status)
        val column = """{"key":"a","label":"A","type":"money"}"""
        val table = decode("""{"kind":"table","columns":[$column],"rows":[],"truncated":false}""")
        assertEquals(ColumnType.STRING, (table as PanelData.Table).columns.single().type)
    }

    @Test
    fun malformedEntriesAreSkippedAndNeverShiftARow() {
        val points = """[["2026-05-04T10:00:00Z",1],["yesterday",2],["2026-05-04T10:00:00Z","3"],[4],null]"""
        val lines = """[{"name":"in","points":$points},{}]"""
        val series = """{"kind":"series","style":"line","series":$lines,"truncated":false}"""
        val line = PanelData.Series.Line("in", listOf(Point(at("10:00:00"), 1.0)))
        assertEquals(listOf(line), (decode(series) as PanelData.Series).series)

        val column = """{"key":"a","label":"A","type":"string"}"""
        val rows = """[["1","2"],["short"],["1","2","3"],"text"]"""
        val table = decode("""{"kind":"table","columns":[$column,$column],"rows":$rows,"truncated":false}""")
        assertEquals(listOf(listOf(Cell.Text("1"), Cell.Text("2"))), (table as PanelData.Table).rows)
        assertThrows(ApiException.Unexpected::class.java) {
            decode("""{"kind":"table","columns":[$column,{}],"rows":$rows,"truncated":false}""")
        }
    }

    @Test
    fun aGaugeIsFilledBetweenItsLimits() {
        fun gauge(value: Double?, max: Double) = PanelData.Gauge(value, 50.0, max, "", null, null, null).fraction
        assertEquals(0.5, gauge(75.0, 100.0))
        assertEquals(1.0, gauge(120.0, 100.0))
        assertEquals(0.0, gauge(10.0, 100.0))
        assertNull(gauge(null, 100.0))
        assertNull(gauge(50.0, 50.0))
    }
}
