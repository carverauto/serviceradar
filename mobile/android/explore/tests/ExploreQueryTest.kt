package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.TimeRange
import io.kotest.property.Arb
import io.kotest.property.arbitrary.arbitrary
import io.kotest.property.arbitrary.bind
import io.kotest.property.arbitrary.choice
import io.kotest.property.arbitrary.constant
import io.kotest.property.arbitrary.enum
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.arbitrary.map
import io.kotest.property.arbitrary.of
import io.kotest.property.arbitrary.orNull
import io.kotest.property.arbitrary.string
import io.kotest.property.checkAll
import java.io.File
import java.time.Duration
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Chips and the text of a query say the same, or the text is the user's own. */
class ExploreQueryTest {
    private fun JsonObject.text(name: String) = getValue(name).jsonPrimitive.contentOrNull

    /** The queries that the server's own test runs. Those without a list belong to the detail screens. */
    private val contract: List<JsonObject> =
        Json.parseToJsonElement(File(checkNotNull(System.getenv("QUERIES"))).readText()).jsonArray.map { it.jsonObject }

    private fun query(entry: JsonObject): ExploreQuery {
        val list = ExploreList.valueOf(checkNotNull(entry.text("list")).uppercase())
        val scope = entry["scope"].takeIf { it != JsonNull }?.jsonObject?.let { scope ->
            Scope(checkNotNull(scope.text("key")), (scope["values"] as JsonArray).map { it.jsonPrimitive.content })
        }
        val choices = entry.getValue("choices").jsonObject.mapValues { it.value.jsonPrimitive.content }
        val query = ExploreQuery(
            list,
            scope,
            // A title such as "All" stands for no choice.
            choices.filter { (group, title) -> list.groups.single { it.title == group }.none != title },
            time = TimeRange.entries.find { it.code == entry.text("time") },
        )
        return entry.text("search")?.let { checkNotNull(query.searching(it)) } ?: query
    }

    @Test
    fun writesAndReadsTheQueriesOfTheContract() {
        val ofLists = contract.filter { it["list"] != JsonNull }
        assertEquals(ExploreList.entries.size, ofLists.map { it["list"] }.distinct().size)
        for (entry in ofLists) {
            val text = checkNotNull(entry.text("text"))
            val query = query(entry)
            assertEquals(entry.text("id"), text, query.text)
            assertEquals(entry.text("id"), query, ExploreQuery.read(query.list, text))
        }
    }

    @Test
    fun detailScreensAskTheQueriesOfTheContract() {
        val device = "sr:00000000-0000-4000-8000-0000000000d1"
        val trace = "0123456789abcdef0123456789abcdef"
        val asks = with(DeviceQueries(device)) {
            listOf(identity, changes, openAlerts, interfaces, cameras).map { it.text }
        } + MetricChart.Agent.entries.flatMap { agent -> TimeRange.entries.map { agent.chart(device, it).query } } +
            MetricChart.traffic(device, index = 3, TimeRange.LAST_24_HOURS).query +
            // The row that led to the trace was written at noon.
            listOf(NOW.plusMillis(250), null).flatMap { at ->
                listOf(TraceQueries.summary(trace, at), TraceQueries.spans(trace, null, at)).map { it.text }
            } +
            TraceQueries.spans(trace, row("""{"timestamp":"2026-06-12T12:00:00.250000Z"}"""), null).text +
            logsOfTrace(age = 45)
        // The screen of an alert is in the app model.
        val expected = contract.filter { it["list"] == JsonNull && it.text("id") != "alert" }.map { it.text("text") }
        assertEquals(emptyList<String?>(), expected - asks.toSet())
    }

    /** The logs of a trace of noon, when the user asks so many days later. */
    private fun logsOfTrace(age: Long): String =
        TraceQueries.logs("0123456789abcdef0123456789abcdef", null, NOW, NOW + Duration.ofDays(age))

    @Test
    fun linksNarrowTheListsAsInTheContract() {
        val queries = DeviceQueries("sr:00000000-0000-4000-8000-0000000000d1")
        val identity = row("""{"hostname":"host01.example.com","ip":"192.0.2.10"}""")
        val links = mapOf(
            "alerts_of_device" to queries.allAlerts(),
            "logs_of_device" to queries.list(ExploreList.LOGS, identity),
            "events_of_device" to queries.list(ExploreList.EVENTS, identity),
            "flows_of_device" to queries.list(ExploreList.FLOWS, identity),
            "logs_of_trace" to logsOfTrace(age = 5),
            "logs_of_older_trace" to logsOfTrace(age = 20),
        )
        for ((id, text) in links) assertEquals(id, contract.single { it.text("id") == id }.text("text"), text)
    }

    /** Text with everything that has a meaning in a query. */
    private val words = Arb.choice(
        Arb.string(0..12),
        Arb.list(Arb.of("\"", "\\", "%", " ", "'", "(", ")", ",", ":", ">", "`", "[", "\n", "a", "1", ".", "é"), 0..8)
            .map { it.joinToString("") },
        Arb.of("192.0.2.10", "192.0.2.", "2001:db8::1", "198.51.100.0/24", "00:00:5E:00:53:01"),
        Arb.of("0123456789abcdef0123456789abcdef", "0123456789ABCDEF0123456789ABCDEF"),
    )

    private val queries: Arb<ExploreQuery> = arbitrary {
        val list = Arb.enum<ExploreList>().bind()
        val keys = listOf("device_uid", "device_id", "trace_id")
        val scopes = keys.mapNotNull { key ->
            val scope = Scope(key, Arb.list(words, 1..3).bind())
            runCatching { ExploreQuery(list, scope) }.getOrNull()?.scope
        }
        val choices = list.groups.mapNotNull { group ->
            Arb.of(group.choices).orNull(0.4).bind()?.let { group.title to it.title }
        }
        val query = ExploreQuery(
            list,
            scopes.firstOrNull()?.takeIf { Arb.int(0..1).bind() == 1 },
            choices.toMap(),
            time = list.defaultTime?.let { Arb.enum<TimeRange>().bind() },
        )
        query.searching(words.bind()) ?: query
    }

    @Test
    fun everyQueryOfTheChipsIsReadBack() {
        var searches = 0
        var scopes = 0
        runBlocking {
            checkAll(5_000, queries) { query ->
                assertEquals(query, ExploreQuery.read(query.list, query.text))
                assertEquals(query.list, ExploreList.of(query.text))
                if (query.search.isNotEmpty()) searches++
                if (query.scope != null) scopes++
            }
        }
        assertTrue("$searches searches and $scopes scopes", searches > 1_000 && scopes > 500)
    }

    /** What a user makes of a query in the editor: words added, taken away, doubled or in another order. */
    private val edited: Arb<Pair<ExploreList, String>> = arbitrary {
        val query = queries.bind()
        val tokens = SrqlText.tokens(query.text).toMutableList()
        repeat(Arb.int(0..2).bind()) {
            val at = Arb.int(0..tokens.size).bind()
            when (Arb.int(0..3).bind()) {
                0 -> tokens.add(at, words.bind())
                1 -> tokens.getOrNull(at)?.let { tokens.add(it) }
                2 -> if (at < tokens.size) tokens.removeAt(at)
                else -> tokens.reverse()
            }
        }
        val gap = Arb.choice(Arb.constant(" "), Arb.constant("  "), Arb.constant("\n")).bind()
        query.list to tokens.joinToString(gap)
    }

    @Test
    fun chipsNeverChangeWhatAQueryAsks() {
        var custom = 0
        runBlocking {
            checkAll(5_000, edited) { (list, text) ->
                val query = ExploreQuery.read(list, text)
                if (query == null) {
                    custom++
                } else {
                    assertEquals(text, SrqlText.tokens(text).sorted(), SrqlText.tokens(query.text).sorted())
                }
            }
        }
        assertTrue("$custom custom queries", custom in 500..4_500)
    }

    @Test
    fun aQueryThatTheChipsCannotSayIsTheUsersOwn() {
        fun read(text: String) = ExploreQuery.read(ExploreList.LOGS, text)
        assertNotNull(read("in:logs  sort:timestamp:desc time:last_1h"))
        for (text in listOf(
            "in:logs sort:timestamp:desc",
            "in:logs time:last_2h sort:timestamp:desc",
            "in:logs time:last_1h time:last_6h sort:timestamp:desc",
            "in:logs time:last_1h sort:timestamp:asc",
            "in:logs body:refused time:last_1h sort:timestamp:desc",
            "in:logs severity_match:any time:last_1h sort:timestamp:desc",
            "in:events time:last_1h sort:timestamp:desc",
        )) {
            assertNull(text, read(text))
        }
    }

    /** The server would refuse it as an address. */
    @Test
    fun anAddressHasNoZerosInFront() {
        val devices = ExploreQuery(ExploreList.DEVICES)
        assertEquals("in:devices ip:\"%192.0.2.010%\" sort:hostname:asc", devices.searching("192.0.2.010")?.text)
        assertEquals("in:devices ip:\"192.0.2.0/24\" sort:hostname:asc", devices.searching("192.0.2.0/24")?.text)
        assertNull(ExploreQuery(ExploreList.FLOWS).searching("192.0.02.1/24"))
    }

    @Test
    fun onlyTextThatCannotBeSearchedForGetsTheHintOfFlows() {
        val flows = ExploreQuery(ExploreList.FLOWS)
        assertNull(flows.hint("192.0.2.0/24"))
        assertNull(flows.hint(""))
        assertEquals("Enter an IP address or a network such as 192.0.2.0/24.", flows.hint("host01"))
        assertNull(flows.searching("host01"))
        // The server would compare, also inside quotes.
        assertNull(ExploreQuery(ExploreList.TRACES).searching(">checkout"))
    }
}
