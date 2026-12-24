package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.PanelView
import com.serviceradar.mobile.dashboards.view.PanelView.Body
import com.serviceradar.mobile.dashboards.view.RowView
import java.io.IOException
import java.time.Instant
import java.time.ZoneOffset
import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What a panel shows for each answer of the server. */
class PanelViewTest {
    private val formats = Formats(ZoneOffset.ofHours(2), Locale.GERMANY)
    private val generatedAt = Instant.parse("2026-05-04T10:20:30Z")

    private fun view(state: PanelState) = PanelView.of(state, formats) { "The server cannot be reached." }

    private fun state(data: PanelData?, error: PanelError? = null) =
        PanelState(PanelResult("panel-1", generatedAt, data, error))

    private fun body(data: PanelData): Body = view(state(data)).body

    private fun figure(data: PanelData) = body(data) as Body.Figure

    private fun rows(data: PanelData): List<RowView> = (body(data) as Body.Rows).rows

    @Test
    fun aPanelWithoutAnAnswerWaitsOrSaysWhy() {
        assertEquals(PanelView(Body.Empty, isLoading = true), view(PanelState(loading = true)))
        val failed = view(PanelState(failure = ApiException.Offline(IOException())))
        assertEquals(Body.Message("The server cannot be reached."), failed.body)
        assertTrue(failed.canRetry)
    }

    @Test
    fun oldDataStaysAndSaysHowOldItIs() {
        val state = state(PanelData.Value(1.0, "1", null, null, null, null))
        val refreshing = view(state.copy(loading = true))
        assertTrue(refreshing.isLoading && refreshing.body is Body.Figure)
        val failed = view(state.copy(failure = ApiException.Offline(IOException())))
        assertEquals(refreshing.body, failed.body)
        assertEquals(listOf("Data from 12:20. The server cannot be reached."), failed.notes)
        assertTrue(failed.canRetry)
    }

    @Test
    fun anErrorOfTheServerIsShownInItsWords() {
        fun view(code: PanelError.Code) = view(state(null, PanelError(code, "Flows need StarRocks.")))
        assertEquals(Body.Message("Flows need StarRocks."), view(PanelError.Code.STARROCKS_REQUIRED).body)
        // Asking again changes nothing for the others.
        assertFalse(view(PanelError.Code.STARROCKS_REQUIRED).canRetry)
        assertFalse(view(PanelError.Code.FORBIDDEN).canRetry)
        assertTrue(view(PanelError.Code.QUERY_FAILED).canRetry)
    }

    @Test
    fun aKindFromTheFutureIsNamedAndOpensInTheBrowser() {
        val body = body(PanelData.Unsupported("sankey")) as Body.Message
        assertTrue("sankey" in body.text && body.opensInBrowser)
        assertEquals(Body.Message("No data"), view(state(null)).body)
    }

    @Test
    fun aCutListSaysSo() {
        val item = PanelData.StatusList.Item("host01.example.com", Severity.CRITICAL, "Down", null)
        val cut = view(state(PanelData.StatusList(listOf(item), truncated = true)))
        assertEquals(listOf("Only a part of the data is shown."), cut.notes)
        assertEquals(emptyList<String>(), view(state(PanelData.StatusList(listOf(item), truncated = false))).notes)
    }

    @Test
    fun aValueHasItsUnitOnlyWhenThereIsOne() {
        fun text(value: Double?, text: String, unit: String?) =
            figure(PanelData.Value(value, text, unit, null, null, null)).text
        assertEquals("12 Mbps", text(12.0, "12", "Mbps"))
        assertEquals("75%", text(75.0, "75", "%"))
        assertEquals("the text has it already", "75%", text(75.0, "75%", "%"))
        assertEquals("No data", text(null, "No data", "%"))
        assertEquals("12", text(12.0, "12", null))
    }

    @Test
    fun aGaugeIsFilledFromItsLeastToItsMost() {
        val gauge = PanelData.Gauge(75.0, 50.0, 100.0, "75", "%", "CPU", Severity.WARNING)
        val shown = figure(gauge)
        assertEquals("50% to 100%", shown.detail)
        assertEquals(PanelView.Meter(0.5f, "Gauge at 75%, from 50% to 100%."), shown.meter)
        assertNull(figure(gauge.copy(value = null, text = "No data")).meter)
    }

    /** The ends of a gauge can be as far apart as a number allows. */
    @Test
    fun aGaugeBetweenTheLargestNumbersIsFilled() {
        val largest = Double.MAX_VALUE
        fun filled(value: Double) =
            figure(PanelData.Gauge(value, -largest, largest, "$value", null, null, null)).meter?.filled
        assertEquals(listOf(0.5f, 1f, 0f), listOf(filled(0.0), filled(largest), filled(-largest)))
    }

    @Test
    fun availabilityCountsWhatIsThere() {
        val shown = figure(PanelData.Availability(0.75, 9.0, 12.0, "75%", null, Severity.CRITICAL))
        assertEquals("9 of 12", shown.detail)
        assertEquals(PanelView.Meter(0.75f, "Availability 75%, from 0% to 100%."), shown.meter)
        assertNull(figure(PanelData.Availability(null, null, null, "No data", null, null)).meter)
    }

    /** The percentage comes from other values, so the trend does not have the unit. */
    @Test
    fun aPercentageHasATrendOfItsValues() {
        fun trend(data: String, points: String) = figure(
            checkNotNull(
                PanelResult.decode(
                    """
                    {"panel_id":"panel-1","type":"gauge","generated_at":"$generatedAt","error":null,
                     "data":{$data,"text":"76","trend":$points}}
                    """.toByteArray(),
                ).data,
            ),
        ).trend

        val points = """[["2026-06-11T12:00:00Z",700],["2026-06-12T12:00:00Z",760]]"""
        val expected = checkNotNull(trend(""""kind":"value","value":760""", points))
        for (data in listOf(
            """"kind":"gauge","value":76,"min":0,"max":100,"unit":"%"""",
            """"kind":"availability","ratio":0.76""",
        )) {
            assertEquals(expected, trend(data, points))
            assertNull(trend(data, "null"))
        }
    }

    @Test
    fun barsStartAtZero() {
        fun bars(vararg values: Double?): List<RowView.Bar?> {
            val items = values.map { PanelData.Categories.Item("SITE01", it, "$it", null) }
            return rows(PanelData.Categories("%", items, truncated = false)).map { it.bar }
        }
        assertEquals(listOf(RowView.Bar(0f, 1f), RowView.Bar(0f, 0.25f), null), bars(80.0, 20.0, null))
        // Below zero they go to the other side.
        assertEquals(listOf(RowView.Bar(0f, 0.25f), RowView.Bar(0.25f, 1f)), bars(-10.0, 30.0))
        assertEquals(listOf(RowView.Bar(0f, 0f)), bars(0.0))
        val largest = Double.MAX_VALUE
        assertEquals(listOf(RowView.Bar(0f, 0.5f), RowView.Bar(0.5f, 1f)), bars(-largest, largest))
        // The smallest number above zero still fills its bar.
        assertEquals(listOf(RowView.Bar(0f, 1f)), bars(Double.MIN_VALUE))
    }

    @Test
    fun aTableRowShowsItsFirstColumnsAndKeepsTheOthers() {
        val columns =
            listOf(
                PanelData.Table.Column("name", "Name", PanelData.Table.ColumnType.STRING),
                PanelData.Table.Column("up", "Up", PanelData.Table.ColumnType.BOOLEAN),
                PanelData.Table.Column("seen", "Seen", PanelData.Table.ColumnType.DATETIME),
                PanelData.Table.Column("octets", "Octets", PanelData.Table.ColumnType.NUMBER),
            )
        val cells =
            listOf(Cell.Text("host01.example.com"), Cell.Bool(false), Cell.Text("2026-05-04T22:30:00Z"), Cell.Empty)
        val row = rows(PanelData.Table(columns, listOf(cells), truncated = false)).single()
        assertEquals("host01.example.com", row.title)
        // In the time zone of the phone, where it is the next day.
        assertEquals("Up: No, Seen: 05.05.2026, 00:30", row.detail)
        assertEquals(RowView.Field("Octets", "-"), row.fields.last())

        val short = rows(PanelData.Table(columns.take(2), listOf(cells.take(2)), truncated = false)).single()
        assertEquals("nothing is left to show", emptyList<RowView.Field>(), short.fields)
        assertEquals(Body.Message("No data"), body(PanelData.Table(columns, emptyList(), truncated = false)))
    }

    @Test
    fun aPivotRowNamesItsColumns() {
        val pivot =
            PanelData.Pivot(
                "Site",
                listOf("up", "down"),
                listOf(PanelData.Pivot.Row("SITE01", listOf(Cell.Number("40.0"), Cell.Number("0.05")))),
                false,
            )
        assertEquals(RowView("SITE01", "up: 40, down: 0.05"), rows(pivot).single())
    }
}
