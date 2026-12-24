package com.serviceradar.mobile.appmodel.parity

import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.appmodel.screens.InterfaceScreen
import com.serviceradar.mobile.appmodel.screens.PortsScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.dashboards.TimeRange
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.InterfaceView
import com.serviceradar.mobile.explore.device.Port
import com.serviceradar.mobile.explore.device.PortChoice
import com.serviceradar.mobile.explore.device.Traffic
import com.serviceradar.mobile.explore.device.title
import com.serviceradar.mobile.explore.text
import java.time.Clock
import java.time.Instant
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** The ports of a device, all and one, in the words of the scenarios. */
class ScenarioPorts(private val formats: Formats, private val clock: Clock, private val ready: () -> AppState.Ready) {
    private val now: Instant
        get() = clock.instant()

    /** Returns false for a word that is about something else. */
    fun perform(tab: Tab, screen: Screen, action: String, parameters: JsonObject): Boolean {
        val screens = ready().screens
        when (screen) {
            is DeviceScreen -> when (action) {
                "open_ports" -> screens.openPorts(tab, screen, ports(screen).firstChoice)

                "open_faults" -> {
                    checkNotNull(ports(screen).faults) { "no port has a fault" }
                    screens.openPorts(tab, screen, ports(screen).choiceOfFaults)
                }

                "open_port" -> open(tab, screen, ports(screen).onPage, parameters)

                else -> return false
            }

            is PortsScreen -> when (action) {
                "open_segment" ->
                    screen.choose(PortChoice.entries.single { it.title == parameters.getValue("segment").text })

                "open_port" -> {
                    val groups = checkNotNull(ports(screen)).groups(screen.choice.value)
                    open(tab, screen.device, groups.flatMap { it.ports }, parameters)
                }

                "load_more" -> screen.rows.loadMore()

                "retry" -> screen.retry()

                else -> return false
            }

            is InterfaceScreen -> return performOnPort(screen, action, parameters)

            else -> return false
        }
        return true
    }

    private fun ports(screen: DeviceScreen) = checkNotNull(screen.page.value.ports()) { "the ports are not here" }

    private fun ports(screen: PortsScreen) = screen.ports(screen.device.page.value, screen.rows.state.value.pages)

    /** One of the [rows] that the user sees. */
    private fun open(tab: Tab, device: DeviceScreen, rows: List<Port>, parameters: JsonObject) {
        val name = parameters.getValue("port").text
        val port = rows.single { it.name == name }
        ready().screens.openInterface(tab, device, port.row)
    }

    private fun performOnPort(screen: InterfaceScreen, action: String, parameters: JsonObject): Boolean {
        fun parameter(name: String) = parameters.getValue(name).text
        when (action) {
            "choose_direction" -> screen.choose(Traffic.entries.single { it.title == parameter("direction") })
            "choose_range" -> screen.choose(TimeRange.entries.single { it.title == parameter("range") })
            "choose_moment" -> screen.choose(Instant.parse(parameter("time")))
            "retry", "pull" -> checkNotNull(screen.traffic).refresh()
            else -> return false
        }
        return true
    }

    /** Null for a key that is about something else. */
    fun value(screen: Screen, key: String): JsonElement? = when (screen) {
        is PortsScreen -> valueOfAll(screen, key)
        is InterfaceScreen -> valueOfOne(screen, key)
        else -> null
    }

    private fun valueOfAll(screen: PortsScreen, key: String): JsonElement? {
        val page = screen.device.page.value
        val ports = checkNotNull(ports(screen)) { "the ports are not here" }
        val (choice, rows) = screen.choice.value to screen.rows.state.value
        return when (key) {
            "title" -> JsonPrimitive(screen.title(page))

            "state" -> JsonPrimitive(PortsScreen.caption(page, formats, now))

            "segments" -> JsonArray(PortChoice.entries.map { JsonPrimitive(ports.title(it)) })

            "segment" -> JsonPrimitive(ports.title(choice))

            "groups" -> JsonArray(
                ports.groups(choice).map { group ->
                    val lines = group.ports.map {
                        row(it.name, it.detail(ports.namesState(choice)), it.value, it.below)
                    }
                    JsonObject(mapOf("title" to JsonPrimitive(group.title), "rows" to JsonArray(lines)))
                },
            )

            "note" -> JsonPrimitive(ports.note(choice))

            "message" -> JsonPrimitive(
                rows.failure?.message(ready().installation.displayName)
                    ?: PortsScreen.emptyText(ports, choice, rows),
            )

            "more" -> JsonPrimitive(rows.hasMore)

            else -> null
        }
    }

    private fun valueOfOne(screen: InterfaceScreen, key: String): JsonElement? = when (key) {
        "title" -> JsonPrimitive(screen.title)
        "state" -> JsonPrimitive(InterfaceView.stateText(screen.row))
        "age" -> JsonPrimitive(InterfaceView.age(screen.row, screen.isOffline, formats, now))
        "alias" -> JsonPrimitive(screen.row.text("if_alias"))
        "traffic" -> screen.traffic?.let { traffic(screen) } ?: JsonNull
        else -> null
    }

    private fun traffic(screen: InterfaceScreen): JsonObject? {
        val state = screen.traffic?.state?.value ?: return null
        val view = InterfaceScreen.view(state, screen.choice.value, formats, now)
        return fields(
            "direction" to view.title,
            "range" to view.range.title,
            "value" to view.value,
            "moment" to view.moment,
            "message" to view.message,
            "failure" to view.failure?.message(ready().installation.displayName),
        )
    }
}
