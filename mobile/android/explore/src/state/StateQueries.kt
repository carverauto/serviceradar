package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.explore.PartQuery
import com.serviceradar.mobile.explore.SrqlText
import java.time.Duration
import java.time.Instant

/** What the app asks to know the state of the installation. `contracts/mobile/state_queries.json` has the same texts. */
object StateQueries {
    /** More offline devices than this are counted by the server. */
    const val MOST_DEVICES = 24
    const val MOST_ALERT_DEVICES = 10
    const val MOST_SITES = 5
    const val MOST_OTHER_ALERTS = 10
    const val MOST_LAST_ALERTS = 50

    private const val OPEN = "status:(pending,escalated,acknowledged)"
    private const val BY_AVAILABILITY = "stats:\"count() as devices by availability\""
    private const val BY_TYPE = "stats:\"count() as devices by type\""
    private const val OFFLINE = "in:devices availability:unavailable"

    val devices = PartQuery("in:devices $BY_AVAILABILITY", 10)

    val devicesByType = limited("in:devices $BY_TYPE", 20)

    /** The most severe first, and of those the ones that nobody has. */
    val openAlerts = limited("in:alerts $OPEN sort:severity:asc,status:desc,triggered_at:desc", 100)
    val lastAlerts = limited("in:alerts time:last_24h sort:triggered_at:desc,id:desc", MOST_LAST_ALERTS)
    val offlineBySite = limited("$OFFLINE stats:\"count() as devices by tags.site\"", 100)
    val openBySeverity = limited("in:alerts $OPEN stats:\"count() as alerts by severity,status\"", 20)
    val resolvedCount =
        limited("in:alerts status:resolved time:last_7d stats:\"count() as alerts by status\"", 1)

    fun devicesOf(uids: List<String>) = limited("in:devices uid:${list(uids)}", MOST_ALERT_DEVICES)

    /** Those of all [sites] when there is none. */
    fun offlineDevices(sites: List<String>) = limited("$OFFLINE${filter(sites)} sort:last_seen:desc", MOST_DEVICES)

    /** The same as a list that the user can go through. */
    fun offlineList(site: String): String = "$OFFLINE${filter(listOf(site))} sort:last_seen:desc"

    fun offlineByType(sites: List<String>) = limited("$OFFLINE${filter(sites)} $BY_TYPE", 20)

    fun devicesBySite(sites: List<String>) =
        limited("in:devices${filter(sites)} stats:\"count() as devices by tags.site\"", MOST_SITES)

    fun site(name: String) = PartQuery("in:devices${filter(listOf(name))} $BY_AVAILABILITY", 10)

    fun replyTime(uid: String, axis: TimeAxis) = PartQuery(
        "in:timeseries_metrics device_id:${SrqlText.quoted(uid)} " +
            "metric_name:(\"icmp_response_time_ns\",\"sweep.host.icmp_response_time_ns\") " +
            "${axis.text} agg:avg series:metric_name sort:timestamp:asc",
        MOST_POINTS,
    )

    fun metric(uid: String, name: String, axis: TimeAxis) = PartQuery(
        "in:timeseries_metrics device_id:${SrqlText.quoted(uid)} metric_name:${SrqlText.quoted(name)} " +
            "${axis.text} agg:avg sort:timestamp:asc",
        MOST_POINTS,
    )

    fun alertsOf(uids: List<String>) =
        limited("in:alerts device_uid:${list(uids)} $OPEN sort:triggered_at:desc,id:desc", MOST_OTHER_ALERTS)

    fun logs(uids: List<String>, axis: TimeAxis) = limited(logsList(uids, axis), 50)

    fun logsList(uids: List<String>, axis: TimeAxis): String =
        "in:logs device_id:${list(uids)} ${axis.range} sort:timestamp:desc"

    private fun limited(text: String, limit: Int) = PartQuery("$text limit:$limit", limit)

    private fun filter(sites: List<String>) = if (sites.isEmpty()) "" else " tags.site:${list(sites)}"

    private fun list(values: List<String>) = values.joinToString(",", "(", ")", transform = SrqlText::quoted)

    /** The server gives no more at once. An answer that goes on after them is not shown. */
    private const val MOST_POINTS = 500
}

/** The time that the page of an alert shows, in whole minutes, and the width of one average in it. */
data class TimeAxis(val start: Instant, val end: Instant) {
    val bucket: Duration = when (Duration.between(start, end)) {
        in Duration.ZERO..Duration.ofHours(3) -> Duration.ofMinutes(1)
        in Duration.ZERO..Duration.ofHours(12) -> Duration.ofMinutes(5)
        in Duration.ZERO..Duration.ofDays(2) -> Duration.ofMinutes(15)
        in Duration.ZERO..Duration.ofDays(14) -> Duration.ofHours(1)
        else -> Duration.ofHours(6)
    }

    internal val range = "time:[$start,$end]"

    internal val text: String
        get() = "$range bucket:${stepText(bucket)}"
}

/** "15m" or "2h", as the server reads it. */
internal fun stepText(bucket: Duration): String {
    val hours = bucket.toHours()
    return if (hours > 0) "${hours}h" else "${bucket.toMinutes()}m"
}
