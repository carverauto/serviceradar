package com.serviceradar.mobile.appmodel.parity

import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.appmodel.screens.AlertsScreen
import com.serviceradar.mobile.appmodel.screens.HomeScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.state.AlertPage
import com.serviceradar.mobile.explore.state.AlertSegment
import com.serviceradar.mobile.explore.state.AlertsOverview
import com.serviceradar.mobile.explore.state.FailureLine
import com.serviceradar.mobile.explore.state.HomeButton
import com.serviceradar.mobile.explore.state.HomeField
import com.serviceradar.mobile.explore.state.HomeOutage
import com.serviceradar.mobile.explore.state.InstallationState
import com.serviceradar.mobile.explore.state.LastHours
import com.serviceradar.mobile.explore.state.ResolveQuestion
import java.time.Clock
import java.time.Instant
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** Home, Alerts and the page of an alert, in the words of the scenarios. */
class ScenarioAlerts(
    private val formats: Formats,
    private val clock: Clock,
    private val cameras: ScenarioCameras,
    private val ready: () -> AppState.Ready,
) {
    private val screens
        get() = ready().screens
    private val state: InstallationState
        get() = screens.monitor.state.value
    private val now: Instant
        get() = clock.instant()

    /** Returns false for a word that is about something else. */
    fun perform(tab: Tab, screen: Screen, action: String, parameters: JsonObject): Boolean {
        when (action) {
            "press" -> press(tab, screen, parameters.getValue("button").text)

            "open_segment" -> {
                val segment = AlertSegment.valueOf(parameters.getValue("segment").text.uppercase())
                (screen as AlertsScreen).choose(segment)
            }

            "open_alert" -> {
                val title = parameters.getValue("title").text
                val alerts = state.open?.alerts.orEmpty() + state.home?.lastAlerts.orEmpty()
                openWhole(tab, checkNotNull(alerts.first { it.title == title }.id), title)
            }

            "pull" -> when {
                screen is HomeScreen && screen.cameras != null -> screen.cameras?.refresh()
                screen is HomeScreen || screen is AlertsScreen -> screens.monitor.refresh(tab)
                else -> return false
            }

            else -> return false
        }
        return true
    }

    private fun openWhole(tab: Tab, id: String, title: String) {
        screens.openAlert(tab, id, title)
        (screens.paths.value.getValue(tab).last() as AlertScreen).seeWhole()
    }

    private fun press(tab: Tab, screen: Screen, button: String) {
        val alerts = screens.alerts
        when {
            alerts.question.value != null -> {
                check(button in setOf(ResolveQuestion.YES, ResolveQuestion.NO)) { "no button $button" }
                alerts.answer(isYes = button == ResolveQuestion.YES)
            }

            alerts.undo.value != null && button == "Undo" -> alerts.takeBack()

            screen is AlertsScreen -> {
                val offered = checkNotNull(overview().button)
                check(button == offered.title) { "no button $button" }
                alerts.acknowledge(offered.alerts, offered.hasMore)
            }

            else -> when (val pressed = field().buttons.single { it.title == button }) {
                is HomeButton.Acknowledge -> alerts.acknowledge(pressed.alerts, pressed.hasMore)

                is HomeButton.Open -> openWhole(tab, checkNotNull(pressed.alert.id), pressed.alert.title)

                is HomeButton.OpenDevice -> screens.openDevice(
                    tab,
                    checkNotNull(pressed.device.uid),
                    pressed.device.name,
                )

                is HomeButton.Resolve ->
                    alerts.change(checkNotNull(pressed.alert.id), pressed.alert.title, AlertAction.Resolve)

                HomeButton.OpenAlerts -> error("the user goes to another tab with open_tab")

                HomeButton.TryAgain, HomeButton.CheckAgain -> screens.monitor.refresh(tab)
            }
        }
    }

    private fun field(): HomeField {
        val home = screens.paths.value.getValue(Tab.HOME).first() as HomeScreen
        return HomeField.of(
            state,
            ready().installation.displayName,
            formats,
            now,
            home.cameras?.let {
                cameras.view(it).sentence
            },
        )
    }

    private fun overview() = checkNotNull(AlertsOverview.of(state, now)) { "no answer yet" }

    /** What the app shows for one key of an `expect` step, or null for a key that is about something else. */
    fun value(tab: Tab, screen: Screen, key: String): JsonElement? = when (key) {
        "tabs" -> texts(ready().areas.tabs.map { it.name.lowercase().replaceFirstChar { first -> first.uppercase() } })

        "badge" -> JsonPrimitive(state.badge(now))

        "red_bar" -> {
            val bar = state.redBar(now).takeIf { tab != Tab.HOME && tab != Tab.ALERTS }
            JsonPrimitive(bar?.alert?.title)
        }

        "confirm" -> screens.alerts.question.value?.let {
            JsonObject(
                mapOf(
                    "title" to JsonPrimitive(it.title),
                    "message" to JsonPrimitive(it.message),
                    "buttons" to texts(listOf(it.yes, it.no)),
                ),
            )
        } ?: JsonNull

        else -> when (screen) {
            is HomeScreen -> valueOfHome(key) ?: screen.cameras?.let { cameras.value(it, key) }
            is AlertsScreen -> valueOfAlerts(screen, key)
            is AlertScreen -> valueOfPage(screen, key)
            else -> null
        }
    }

    private fun valueOfHome(key: String): JsonElement? = when (key) {
        "field" -> field().let {
            JsonObject(
                mapOf(
                    "state" to JsonPrimitive(it.situation.name.lowercase()),
                    "title" to JsonPrimitive(it.title),
                    "detail" to JsonPrimitive(it.detail),
                    "buttons" to texts(it.buttons.map { button -> button.title }),
                ),
            )
        }

        "failure" -> JsonArray(HomeOutage.of(state, now)?.lines.orEmpty().map(::describe))

        "others" -> texts(HomeOutage.others(state, now).map { it.text })

        "last_hours" -> JsonArray(
            LastHours.of(state, formats, now).map {
                fields("time" to formats.point(it.at, now), "title" to it.title, "detail" to it.detail)
            },
        ).takeUnless { state.access.hasAlerts && state.home?.let { it.lastAlerts == null } == true } ?: JsonNull

        "devices_by_type" -> JsonArray(HomeOutage.allByType(state).map(::describe))

        else -> null
    }

    private fun describe(line: FailureLine) = JsonObject(
        buildMap {
            put("name", JsonPrimitive(line.name))
            put("count", JsonPrimitive(line.count))
            line.whole?.let { put("of", JsonPrimitive(it)) }
            line.starts(formats, now).takeIf { it.isNotEmpty() }?.let { put("starts", texts(it)) }
            if (line.isFirst) put("first", JsonPrimitive(true))
        },
    )

    private fun valueOfAlerts(screen: AlertsScreen, key: String): JsonElement? = when (key) {
        "segments" -> texts(overview().titles.values.toList())

        "counts" -> texts(overview().counts.map { "${it.severity} ${it.count}" })

        "band" -> JsonArray(overview().band.map { fields("title" to it.alert.title, "detail" to it.detail) })

        "groups" -> {
            val groups = if (screen.segment.value == AlertSegment.SNOOZED) overview().snoozed else overview().open
            JsonArray(
                groups.map { group ->
                    JsonObject(
                        mapOf("title" to JsonPrimitive(group.title), "rows" to texts(group.alerts.map { it.title })),
                    )
                },
            )
        }

        "more" -> JsonPrimitive(overview().hasMore)

        else -> null
    }

    private fun page(screen: AlertScreen): AlertPage {
        val alert = (screen.alert.state.value as PartState.Shown).value
        return AlertPage.of(alert, screen.around.value, ready().account.email, formats, now)
    }

    private fun valueOfPage(screen: AlertScreen, key: String): JsonElement? = when (key) {
        "detail" -> JsonPrimitive(page(screen).detail)

        "from" -> JsonPrimitive(screen.around.value?.axis?.let { formats.point(it.start, now) })

        "lanes" -> {
            val page = page(screen)
            val metric = page.metric?.let { it.name to it.value }
            JsonArray(
                (page.lanes.map { it.name to it.value } + listOfNotNull(metric))
                    .map { (name, value) -> fields("name" to name, "value" to value) },
            )
        }

        "device" -> page(screen).device?.let { fields("title" to it.title, "detail" to it.detail) } ?: JsonNull

        "site" -> JsonPrimitive(page(screen).site)

        "others" -> texts(screen.around.value?.others.orEmpty().map { it.title })

        "logs" -> texts(page(screen).logs.map { it.text })

        "history" -> JsonArray(page(screen).history.map { fields("time" to it.time, "text" to it.text) })

        else -> null
    }

    private fun fields(vararg pairs: Pair<String, String>) = JsonObject(
        pairs.toMap().mapValues {
            JsonPrimitive(it.value)
        },
    )

    private fun texts(items: List<String>) = JsonArray(items.map(::JsonPrimitive))
}
