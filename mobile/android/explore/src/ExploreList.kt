package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.TimeRange.LAST_24_HOURS
import com.serviceradar.mobile.dashboards.TimeRange.LAST_7_DAYS
import com.serviceradar.mobile.dashboards.TimeRange.LAST_HOUR

/** A chip. One of its [choices] can be set. */
data class Group(val title: String, val choices: List<Choice>, val none: String? = null)

/** What a choice adds to the query. It can also bring another order. */
data class Choice(val title: String, val tokens: List<String>, val sort: String? = null) {
    constructor(title: String, token: String) : this(title, listOf(token))
}

/** The search field. [hint] is what the user reads below it, when there is something to know. */
class SearchField internal constructor(
    val placeholder: String,
    val hint: String? = null,
    /** The hint only counts when the text cannot be searched for. */
    internal val hintsOnlyOnMistake: Boolean = false,
    internal val clean: (String) -> String = { it },
    /** Returns null when the text cannot be searched for. */
    internal val token: (String) -> String?,
)

/** The lists of the app, each over one entity of the query language. */
enum class ExploreList(
    val entity: String,
    val title: String,
    val pageSize: Int,
    val defaultTime: TimeRange?,
    internal val sort: String,
    val groups: List<Group>,
    val search: SearchField,
    /** What a link from another screen can narrow the list to. */
    internal val scopes: Set<String>,
) {
    DEVICES(
        entity = "devices",
        title = "Devices",
        pageSize = 100,
        defaultTime = null,
        // Offline ones come first, then the unknown ones.
        sort = "sort:is_available:asc,availability:asc,hostname:asc",
        groups = listOf(
            Group(
                "Availability",
                listOf(
                    Choice("Online", "availability:available"),
                    Choice("Offline", "availability:unavailable"),
                    Choice("Unknown", "availability:unknown"),
                ),
            ),
            Group("Added", listOf(Choice("Last 7 days", "first_seen:last_7d"))),
        ),
        search = SearchField("Hostname, IP or MAC address", token = ::deviceToken),
        scopes = emptySet(),
    ),
    ALERTS(
        entity = "alerts",
        title = "Alerts",
        pageSize = 50,
        defaultTime = LAST_7_DAYS,
        // Only this form gives alerts of the same second a fixed order.
        sort = "sort:triggered_at:desc,id:desc",
        groups = listOf(
            Group(
                "Status",
                listOf(
                    Choice("Open", "status:(pending,escalated)"),
                    Choice("Acknowledged", "status:acknowledged"),
                    Choice("Resolved", "status:resolved"),
                ),
                none = "All",
            ),
            Group(
                "Severity",
                listOf(
                    Choice("Critical", "severity:(critical,emergency)"),
                    Choice("Warning", "severity:warning"),
                    Choice("Info", "severity:info"),
                ),
            ),
        ),
        search = SearchField("Title") { contains("title", it) },
        scopes = setOf("device_uid"),
    ),
    LOGS(
        entity = "logs",
        title = "Logs",
        pageSize = 50,
        defaultTime = LAST_24_HOURS,
        sort = "sort:timestamp:desc",
        groups = listOf(
            Group(
                "Severity",
                listOf(
                    logSeverity("Errors", listOf("fatal", "emergency", "alert"), listOf("error", "err", "critical")),
                    logSeverity("Warnings", listOf("warning", "warn"), emptyList()),
                ),
            ),
        ),
        search = SearchField("Text in the message") { contains("body", it) },
        scopes = setOf("device_id", "trace_id"),
    ),
    EVENTS(
        entity = "events",
        title = "Events",
        pageSize = 50,
        defaultTime = LAST_24_HOURS,
        sort = "sort:time:desc",
        groups = listOf(
            Group(
                "Severity",
                listOf(
                    Choice("High and above", "severity:(High,Critical,Fatal)"),
                    Choice("Medium", "severity:Medium"),
                ),
            ),
        ),
        search = SearchField("Text in the message") { contains("message", it) },
        scopes = setOf("device_uid"),
    ),
    TRACES(
        entity = "otel_trace_summaries",
        title = "Traces",
        pageSize = 100,
        defaultTime = LAST_24_HOURS,
        sort = "sort:timestamp:desc",
        groups = listOf(
            Group("Errors", listOf(Choice("With errors", "error_count:>0"))),
            Group("Duration", listOf(Choice("Over 1 second", "duration_ms:>1000"))),
        ),
        search = SearchField(
            "Service or trace ID",
            hint = "Enter the whole service name.",
            clean = { if (TRACE_ID.matches(it)) it.lowercase() else it },
            token = ::traceToken,
        ),
        scopes = emptySet(),
    ),
    METRICS(
        entity = "otel_metrics",
        title = "Metrics",
        pageSize = 100,
        defaultTime = LAST_24_HOURS,
        sort = "sort:timestamp:desc",
        groups = listOf(Group("Speed", listOf(Choice("Slow only", "is_slow:true")))),
        search = SearchField("Service") { contains("service_name", it) },
        scopes = emptySet(),
    ),
    FLOWS(
        entity = "flows",
        title = "Flows",
        pageSize = 100,
        defaultTime = LAST_HOUR,
        sort = "sort:time:desc",
        groups = listOf(
            Group(
                "Direction",
                listOf(
                    Choice("Inbound", "direction:inbound"),
                    Choice("Outbound", "direction:outbound"),
                    Choice("Internal", "direction:internal"),
                ),
            ),
            Group(
                "Protocol",
                listOf(Choice("TCP", "protocol_group:tcp"), Choice("UDP", "protocol_group:udp")),
            ),
            Group("Order", listOf(Choice("Largest first", emptyList(), sort = "sort:bytes_total:desc"))),
        ),
        search = SearchField(
            "IP address or network",
            hint = "Enter an IP address or a network such as 192.0.2.0/24.",
            hintsOnlyOnMistake = true,
            token = ::flowToken,
        ),
        scopes = setOf("device_id"),
    ),
    ;

    /** What the list shows when nothing matches. */
    fun emptyText(query: ExploreQuery?): String =
        "No ${title.lowercase()} match." + if (query?.time == null) "" else " Try a longer time range."

    /** The choices of a list that nobody has touched. */
    internal val defaultChoices: Map<String, String>
        get() = if (this == ALERTS) mapOf("Status" to "Open") else emptyMap()

    companion object {
        /** The list that [text] can be shown in, or null when its answer is not made of the rows of a list. */
        fun of(text: String): ExploreList? {
            val entity = SrqlText.entity(text) ?: return null
            return entries.find { it.entity == entity }?.takeIf { !SrqlText.isSummary(text) }
        }
    }
}

internal val TRACE_ID = Regex("[0-9a-fA-F]{32}")
private val DIGITS_AND_DOTS = Regex("[0-9]*\\.[0-9.]*")

/** The percent signs also keep the text from being read as a comparison. */
private fun contains(field: String, text: String) = "$field:${SrqlText.quoted("%$text%")}"

private fun deviceToken(text: String): String = when {
    IpText.isAddress(text) || IpText.isNetwork(text) -> "ip:${SrqlText.quoted(text)}"
    DIGITS_AND_DOTS.matches(text) -> contains("ip", text)
    IpText.isMac(text) -> "mac:${SrqlText.quoted(text)}"
    else -> contains("hostname", text)
}

private fun traceToken(text: String): String? = when {
    TRACE_ID.matches(text) -> "trace_id:${SrqlText.quoted(text)}"

    // The server would read it as a comparison, also in quotes.
    text.startsWith("<") || text.startsWith(">") -> null

    else -> "service_name:${SrqlText.quoted(text)}"
}

private fun flowToken(text: String): String? = when {
    IpText.isAddress(text) -> "ip:${SrqlText.quoted(text)}"
    IpText.isNetwork(text) -> "cidr:${SrqlText.quoted(text)}"
    else -> null
}

/** The filter of the web interface, so that a phone and a web card find the same rows. */
private fun logSeverity(title: String, first: List<String>, second: List<String>): Choice {
    fun numbered(name: String) = listOf("", "2", "3", "4").map { "severity_number_$name$it" }
    val isError = second.isNotEmpty()
    val words =
        if (isError) first + numbered("fatal") + second + numbered("error") else first + numbered("warn")
    val numbers = if (isError) "21,22,23,24,17,18,19,20" else "13,14,15,16"
    return Choice(
        title,
        listOf("severity:(${words.joinToString(",")})", "severity_number:($numbers)", "severity_match:any"),
    )
}
