package com.serviceradar.mobile.appmodel.parity

import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.appmodel.screens.DevicesScreen
import com.serviceradar.mobile.appmodel.screens.PortsScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.RowsView
import com.serviceradar.mobile.explore.SnoozeTime
import com.serviceradar.mobile.explore.Stale
import com.serviceradar.mobile.explore.device.DeviceGroup
import com.serviceradar.mobile.explore.device.DevicesSegment
import com.serviceradar.mobile.explore.device.Uptime
import com.serviceradar.mobile.explore.device.title
import com.serviceradar.mobile.explore.row
import java.time.Clock
import java.time.Instant
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonPrimitive

/** The tab Devices and the page of a device, in the words of the scenarios. */
class ScenarioDevices(
    private val formats: Formats,
    private val clock: Clock,
    private val ready: () -> AppState.Ready,
) {
    private val screens
        get() = ready().screens
    private val now: Instant
        get() = clock.instant()

    /** Returns false for a word that is about something else. */
    fun perform(tab: Tab, screen: Screen, action: String, parameters: JsonObject): Boolean = when (screen) {
        is DevicesScreen -> performOnTab(tab, screen, action, parameters)
        is DeviceScreen -> performOnPage(tab, screen, action, parameters)
        else -> false
    }

    private fun performOnTab(tab: Tab, screen: DevicesScreen, action: String, parameters: JsonObject): Boolean {
        fun parameter(name: String) = parameters.getValue(name).text
        when (action) {
            "open_segment" -> screen.choose(segments(screen).keys.single { it.title == parameter("segment") })

            "choose_site" -> {
                val site = parameters.getValue("site").jsonPrimitive.contentOrNull
                check(site == null || tally(screen)?.sites.orEmpty().any { it.site == site }) { "no site $site" }
                screen.chooseSite(site)
            }

            "search" -> screen.filter.search(parameter("text"))

            "choose" -> {
                val group = screen.filter.list.groups.single { it.title == parameter("group") }
                screen.filter.choose(group, parameter("choice"))
            }

            "pull" -> screen.refresh()

            "load_more" -> screen.rows.loadMore()

            "open_row" -> {
                val row = rows(screen).rows[parameters.getValue("index").jsonPrimitive.int]
                screens.openRow(tab, ExploreList.DEVICES, row)
            }

            else -> return false
        }
        return true
    }

    private fun performOnPage(tab: Tab, screen: DeviceScreen, action: String, parameters: JsonObject): Boolean {
        fun parameter(name: String) = parameters.getValue(name).text
        when (action) {
            "open_ports" -> screens.openPorts(tab, screen)

            "choose_measure" ->
                screen.choose(screen.page.value.measures().single { it.title == parameter("measure") })

            "choose_range" -> screen.choose(TimeRange.entries.single { it.title == parameter("range") })

            "choose_moment" -> screen.choose(Instant.parse(parameter("time")))

            "alert_action" -> {
                val alert = checkNotNull(screen.page.value.alertToAnswer()) { "no alert to answer" }
                val duration = parameters["duration"]?.text
                screens.alerts.change(alert.id.orEmpty(), alert.title, alertAction(parameter("action"), duration))
            }

            "pull" -> screen.refresh()

            else -> return false
        }
        return true
    }

    /** What the [screen] shows for one key of an `expect` step, or null for a key that is about something else. */
    fun value(screen: Screen, key: String): JsonElement? = when (screen) {
        is DevicesScreen -> valueOfTab(screen, key)
        is DeviceScreen -> valueOfPage(screen, key)
        is PortsScreen -> valueOfPorts(screen, key)
        else -> null
    }

    /** With a search or a filter the list is about all devices. */
    private fun tally(screen: DevicesScreen) = screen.tally.value?.takeIf { screen.filter.state.value.isPlain }

    private fun segments(screen: DevicesScreen) = tally(screen)?.segments(screen.choice.value.site).orEmpty()

    private fun rows(screen: DevicesScreen): RowsView {
        val empty = screen.emptyText(ready().installation.displayName)
        return RowsView.of(screen.rows.state.value, empty, {
            it.message(ready().installation.displayName)
        }) { row, at ->
            ExploreList.DEVICES.row(row, formats, at)
        }
    }

    private fun groups(screen: DevicesScreen): List<DeviceGroup> {
        val view = rows(screen)
        return DeviceGroup.of(view.rows, !view.hasMore, tally(screen), screen.choice.value, formats, now)
    }

    private fun valueOfTab(screen: DevicesScreen, key: String): JsonElement? = when (key) {
        "sites" -> JsonArray(
            tally(screen)?.firstSites.orEmpty().map { fields("name" to it.name, "text" to it.text) },
        )

        "more_sites" -> JsonPrimitive(tally(screen)?.moreSites)

        "segments" -> texts(segments(screen).map(::segment))

        "segment" -> {
            val chosen = tally(screen)?.segment(screen.choice.value)
            JsonPrimitive(segments(screen).entries.find { it.key == chosen }?.let(::segment))
        }

        "groups" -> JsonArray(
            groups(screen).map { group ->
                val rows = group.rows.map { row(it.name, it.detail, it.value, it.below) }
                JsonObject(mapOf("title" to JsonPrimitive(group.title), "rows" to JsonArray(rows)))
            },
        )

        "rows_failure" -> JsonPrimitive(
            Stale.of(screen.stale.value, screen.rows.state.value)
                ?.text({ it.message(ready().installation.displayName) }, formats, now),
        )

        "query" -> JsonPrimitive(screen.text)

        "custom" -> JsonPrimitive(screen.filter.state.value.query == null)

        "rows" -> texts(rows(screen).rows.map { it.row.title })

        "more" -> JsonPrimitive(rows(screen).hasMore)

        "message" -> JsonPrimitive(rows(screen).let { (it.failure ?: it.empty).takeIf { _ -> it.rows.isEmpty() } })

        else -> null
    }

    private fun segment(entry: Map.Entry<DevicesSegment, Int>) = entry.key.withCount(entry.value)

    private fun valueOfPage(screen: DeviceScreen, key: String): JsonElement? {
        val page = screen.page.value
        val view = page.view(formats, now)
        return when (key) {
            "title" -> JsonPrimitive(view?.title ?: screen.title)

            "sentence" -> JsonPrimitive(view?.sentence)

            "place" -> JsonPrimitive(view?.place)

            "note" -> JsonPrimitive(view?.note)

            "last_reply" -> JsonPrimitive(page.lastReply(now)?.title(formats, now))

            "site" -> JsonPrimitive(page.siteText())

            "logs" -> texts(page.logs(formats, now).map { it.text })

            "alerts" -> texts(page.openAlerts().map { it.title })

            "actions" -> {
                val alert = page.alertToAnswer()?.takeIf { ready().areas.canChangeAlerts }
                texts(alert?.actions(now).orEmpty().map { it.label })
            }

            "availability" -> page.uptime(now)?.let(::uptime) ?: JsonNull

            "ports" -> page.ports()?.let {
                JsonObject(
                    mapOf(
                        "title" to JsonPrimitive(it.title),
                        "drawn" to JsonPrimitive(it.drawn.size),
                        "state" to JsonPrimitive(it.age(formats, now)),
                    ),
                )
            } ?: JsonNull

            "faults" -> texts(page.ports()?.takeIf { it.drawn.isNotEmpty() }?.faults.orEmpty().map { it.name })

            "ports_note" -> JsonPrimitive(page.portsNote)

            "measures" -> texts(page.measures().map { it.title })

            "measure" -> page.measure()?.let { measure ->
                val sample = page.measureLine(now)?.at(page.choice.at)
                fields(
                    "name" to measure.title,
                    "range" to page.choice.range.title,
                    "at" to sample?.at?.toString(),
                    "value" to sample?.value?.let(measure::text),
                )
            } ?: JsonNull

            "sections" -> JsonObject(
                page.sections(now).entries.filter { it.key.isAsked }.associate { (section, isFailed) ->
                    section.title to JsonPrimitive(if (isFailed) "failed" else "shown")
                },
            )

            "parts" -> texts(page.sections(now).keys.map { it.title })

            else -> null
        }
    }

    private fun uptime(uptime: Uptime) = JsonObject(
        mapOf(
            "title" to JsonPrimitive(uptime.title),
            "detail" to JsonPrimitive(uptime.detail),
            "parts" to JsonArray(
                uptime.parts.map { fields("state" to it.state.word, "from" to "${it.from}", "to" to "${it.to}") },
            ),
        ),
    )

    private fun valueOfPorts(screen: PortsScreen, key: String): JsonElement? {
        val page = screen.device.page.value
        val state = screen.rows.state.value
        return when (key) {
            "title" -> JsonPrimitive(screen.title(page))

            "state" -> JsonPrimitive(page.portsState(formats, now))

            "groups" -> JsonArray(
                screen.ports(page, state.pages)?.groups.orEmpty().map { group ->
                    val rows = group.ports.map { row(it.name, it.detail, it.value, it.below) }
                    JsonObject(mapOf("title" to JsonPrimitive(group.title), "rows" to JsonArray(rows)))
                },
            )

            "more" -> JsonPrimitive(state.hasMore)

            else -> null
        }
    }

    private fun row(name: String, detail: String?, value: String?, below: String?) =
        fields("name" to name, "detail" to detail, "value" to value, "below" to below)

    private fun fields(vararg pairs: Pair<String, String?>) =
        JsonObject(pairs.toMap().mapValues { JsonPrimitive(it.value) })

    private fun texts(items: List<String>) = JsonArray(items.map(::JsonPrimitive))
}

/** An action by the [name] that the server has for it. */
fun alertAction(name: String, duration: String?): AlertAction = when (name) {
    "acknowledge" -> AlertAction.Acknowledge
    "snooze" -> AlertAction.Snooze(SnoozeTime.entries.single { it.code == duration })
    "unsnooze" -> AlertAction.Unsnooze
    "resolve" -> AlertAction.Resolve
    else -> error("unknown alert action $name")
}
