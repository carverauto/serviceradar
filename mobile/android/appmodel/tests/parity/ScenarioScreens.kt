package com.serviceradar.mobile.appmodel.parity

import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.ObserveItem
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.appmodel.screens.CameraListScreen
import com.serviceradar.mobile.appmodel.screens.CameraScreen
import com.serviceradar.mobile.appmodel.screens.DeviceScreen
import com.serviceradar.mobile.appmodel.screens.DeviceSection
import com.serviceradar.mobile.appmodel.screens.EditorScreen
import com.serviceradar.mobile.appmodel.screens.ExploreScreen
import com.serviceradar.mobile.appmodel.screens.ListScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.cameras.FakeMedia
import com.serviceradar.mobile.dashboards.DashboardType
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.MapLink
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.explore.DeviceView
import com.serviceradar.mobile.explore.ExploreRow
import com.serviceradar.mobile.explore.Part
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.RowsView
import com.serviceradar.mobile.explore.SavedQueries
import com.serviceradar.mobile.explore.SnoozeTime
import com.serviceradar.mobile.explore.row
import java.time.Clock
import java.time.ZoneOffset
import java.util.Locale
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonPrimitive

/** Devices, observability data and alerts of the signed-in user, in the words of the scenarios. */
@OptIn(ExperimentalCoroutinesApi::class)
class ScenarioScreens(
    private val test: TestScope,
    media: FakeMedia,
    private val clock: Clock,
    private val state: () -> AppState,
) {
    private val formats = Formats(ZoneOffset.UTC, Locale.US, is24Hour = true)
    private var tab = Tab.HOME
    private val cameras = ScenarioCameras(media) { ready }
    private val alerts = ScenarioAlerts(formats, clock, cameras) { ready }

    /** The screen that the user looks at, and what it does meanwhile. */
    private var visible: Pair<Screen, Job>? = null

    /** The app asks for the state of the installation as long as the user looks at this tab. */
    private var watched: Pair<Tab, Job>? = null

    /** The user has opened Home or Alerts. */
    var hasState = false
        private set

    private val ready
        get() = state() as AppState.Ready
    private val screens
        get() = ready.screens
    private val shown: Screen
        get() = screens.paths.value.getValue(tab).last()

    private inline fun <reified S : Screen> shown(): S = shown as? S ?: error("$shown is shown")

    /** The user looks at a screen that goes on by itself. */
    val hasClock: Boolean
        get() = visible != null || watched != null

    /** Another installation or a new start begins at home. */
    fun leave() {
        cover()
        hasState = false
        tab = Tab.HOME
    }

    /** The user no longer sees the app. */
    fun cover() {
        visible?.second?.cancel()
        visible = null
        watched?.second?.cancel()
        watched = null
    }

    /** Returns false for a word that is about something else. */
    fun perform(action: String, parameters: JsonObject): Boolean {
        fun parameter(name: String) = parameters.getValue(name).text
        fun index() = parameters.getValue("index").jsonPrimitive.int
        if (state() !is AppState.Ready) return false
        if (cameras.perform(shown, action, parameters)) {
            if (action == "search") test.testScheduler.advanceTimeBy(TYPING_MILLIS)
            return true
        }
        if (alerts.perform(tab, shown, action, parameters)) {
            look()
            return true
        }
        when (action) {
            "see_home" -> {
                tab = Tab.HOME
                hasState = true
            }

            "go_back" -> screens.back(tab)

            "open_section_row" -> {
                check(ready.areas.canOpenCameras) { "no link to a camera" }
                check(parameter("section") == DeviceSection.CAMERAS.title) { "only cameras open from a section" }
                val rows = (shown<DeviceScreen>().cameras.state.value as PartState.Shown).value
                screens.openCamera(tab, checkNotNull(Camera.of(rows[index()])))
            }

            "open_tab" -> {
                tab = tab(parameter("tab"))
                check(tab in ready.areas.tabs) { "no tab $tab" }
                hasState = hasState || tab == Tab.ALERTS
            }

            "open_list" -> screens.openList(tab, word(parameter("list")))

            "search" -> shown<ListScreen>().search(parameter("text"))

            "choose" -> {
                val list = shown<ListScreen>()
                list.choose(list.list.groups.single { it.title == parameter("group") }, parameter("choice"))
            }

            "edit_query" -> {
                screens.openEditor(tab, shown<ListScreen>().state.value.text)
                parameter("text").let { shown<EditorScreen>().edit(it, it.length) }
                screens.run(tab)
            }

            "pull" -> shown<ListScreen>().rows.refresh()

            "load_more" -> shown<ListScreen>().rows.loadMore()

            "open_row" -> {
                when (val screen = shown) {
                    is CameraListScreen -> screens.openCamera(tab, cameras.camera(screen, index()))
                    else -> screens.openRow(tab, shown<ListScreen>().list, rows().rows[index()])
                }
            }

            "open_link" -> openLink(parameter("type"), parameter("id"), parameter("title"))

            "alert_action" -> {
                val screen = shown<AlertScreen>()
                screens.alerts.change(
                    screen.id,
                    screen.title,
                    action(parameter("action"), parameters["duration"]?.text),
                )
            }

            "save_query" -> {
                val name = checkNotNull(SavedQueries.name(parameter("name")))
                screens.savedQueries.save(name, shown<ListScreen>().state.value.text)
            }

            "open_saved_query" -> {
                val query = checkNotNull(screens.savedQueries.state.value.named(parameter("name")))
                screens.openQuery(tab, query.text)
            }

            else -> return false
        }
        look()
        return true
    }

    private fun openLink(type: String, id: String, title: String) {
        val link =
            when (type) {
                "device" -> MapLink.Device(id)
                "alert" -> MapLink.Alert(id)
                "dashboard" -> MapLink.OfDashboard(DashboardType.AUTHORED, id)
                else -> error("unknown link $type")
            }
        check(ready.areas.canOpen(link)) { "no link to $type" }
        screens.open(tab, link, title)
    }

    private fun action(name: String, duration: String?): AlertAction = when (name) {
        "acknowledge" -> AlertAction.Acknowledge
        "snooze" -> AlertAction.Snooze(SnoozeTime.entries.single { it.code == duration })
        "unsnooze" -> AlertAction.Unsnooze
        "resolve" -> AlertAction.Resolve
        else -> error("unknown alert action $name")
    }

    /** Some screens are seen until the user goes to another one. */
    fun see() {
        val ready = state() as? AppState.Ready
        val screen = ready?.let { shown }
        if (visible?.first != screen || (watched != null && watched?.first != tab)) cover()
        if (ready == null || screen == null) return
        if (hasState && watched == null) {
            watched = tab to test.backgroundScope.launch { screens.monitor.watch(tab) }
        }
        val isLong = hasState || screen is CameraListScreen || screen is CameraScreen
        if (visible == null && isLong) visible = screen to test.backgroundScope.launch { screen.whileShown() }
    }

    /** The user sees the screen for a moment, with all of its sections. */
    private fun look() {
        see()
        val screen = shown
        if (screen is DeviceScreen) sections(screen).values.forEach { it.show() }
        if (visible != null) return
        if (screen !is ListScreen && screen !is DeviceScreen && screen !is AlertScreen) return
        val visible = test.launch { screen.whileShown() }
        test.testScheduler.advanceTimeBy(LOOK_MILLIS)
        visible.cancel()
    }

    /** The sections that ask the server, by what stands above them. */
    private fun sections(screen: DeviceScreen): Map<String, Part<*>> = buildMap {
        for (section in DeviceSection.of(ready.areas)) {
            when (section) {
                DeviceSection.AVAILABILITY -> put(section.title, screen.changes)
                DeviceSection.ALERTS -> put(section.title, screen.openAlerts)
                DeviceSection.CHARTS -> screen.charts.forEach { (agent, chart) -> put(agent.title, chart.rows) }
                DeviceSection.INTERFACES -> put(section.title, screen.interfaces)
                DeviceSection.CAMERAS -> put(section.title, screen.cameras)
                DeviceSection.LINKS -> Unit
            }
        }
    }

    private fun rows(): RowsView {
        val screen = shown<ListScreen>()
        val empty = screen.list.emptyText(screen.state.value.query)
        return RowsView.of(screen.rows.state.value, empty, { it.message(ready.installation.displayName) }) { row, at ->
            screen.list.row(row, formats, at)
        }
    }

    /** What the app shows for one key of an `expect` step, or null for a key that is about something else. */
    fun value(key: String): JsonElement? =
        cameras.value(shown, key) ?: alerts.value(tab, shown, key) ?: valueOfOther(key)

    private fun valueOfOther(key: String): JsonElement? = when (key) {
        "menu" -> {
            shown<ExploreScreen>()
            texts(ready.areas.observe.map(::describe))
        }

        "query" -> JsonPrimitive(shown<ListScreen>().state.value.text)

        "custom" -> JsonPrimitive(shown<ListScreen>().state.value.query == null)

        "rows" -> texts(rows().rows.map { row: ExploreRow -> row.row.title })

        "more" -> JsonPrimitive(shown<ListScreen>().rows.state.value.hasMore)

        "title" -> JsonPrimitive(title())

        "sections" -> JsonObject(
            sections(shown<DeviceScreen>()).mapValues { (_, part) ->
                JsonPrimitive(part.state.value.let { it::class.simpleName }?.lowercase())
            },
        )

        "actions" -> texts(
            alert()?.takeIf { ready.areas.canChangeAlerts }?.actions(clock.instant()).orEmpty().map { it.label },
        )

        "message" -> JsonPrimitive(message())

        "saved_queries" -> {
            screens.savedQueries.load()
            test.testScheduler.advanceUntilIdle()
            texts(checkNotNull(screens.savedQueries.state.value.queries).map { it.name })
        }

        else -> null
    }

    private fun describe(item: ObserveItem): String {
        val reason = (item as? ObserveItem.OfList)?.availability?.message(item.title)
        return listOfNotNull(item.title, reason).joinToString(": ")
    }

    private fun title(): String = when (val screen = shown) {
        is DeviceScreen -> (screen.identity.state.value as? PartState.Shown)?.value
            ?.let(DeviceView::title) ?: screen.title

        is AlertScreen -> alert()?.title ?: screen.title

        else -> error("$screen has no title")
    }

    private fun alert() = (shown<AlertScreen>().alert.state.value as? PartState.Shown)?.value

    private fun message(): String? = when (val screen = shown) {
        is AlertScreen -> screen.result.value?.message(ready.installation.displayName, formats)
        else -> rows().let { view -> (view.failure ?: view.empty).takeIf { view.rows.isEmpty() } }
    }

    /** The older scenarios have two tabs for what is in Explore now. */
    private fun tab(name: String) = if (name in setOf("observe", "dashboards")) Tab.EXPLORE else word<Tab>(name)

    private inline fun <reified E : Enum<E>> word(name: String): E = enumValueOf(name.uppercase())

    private fun texts(items: List<String>) = JsonArray(items.map(::JsonPrimitive))

    private companion object {
        /** Longer than the pause of the search field, and shorter than the time until a refresh. */
        const val LOOK_MILLIS = 5_000L

        /** Longer than the pause of the search field. */
        const val TYPING_MILLIS = 500L
    }
}
