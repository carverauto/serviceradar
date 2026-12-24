package com.serviceradar.mobile.appmodel.parity

import com.serviceradar.mobile.appmodel.AppLock
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.ConnectProblem
import com.serviceradar.mobile.appmodel.LockDelay
import com.serviceradar.mobile.appmodel.Phone
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.appmodel.screens.DashboardScreen
import com.serviceradar.mobile.appmodel.screens.FolderScreen
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.core.SignInAttempt
import com.serviceradar.mobile.dashboards.DashboardEntry
import com.serviceradar.mobile.dashboards.FolderPage
import com.serviceradar.mobile.dashboards.MapData
import com.serviceradar.mobile.dashboards.PagedList
import com.serviceradar.mobile.dashboards.PanelData
import com.serviceradar.mobile.dashboards.PanelState
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.PanelView
import java.time.ZoneOffset
import java.util.Locale
import kotlinx.coroutines.test.TestScope
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.int
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive

/** The app on a phone, used and read in the words of the scenarios. */
class ScenarioPhone(test: TestScope) {
    val server = ScenarioServer()
    private val phone = Phone(test, server)
    private val explorer = ScenarioScreens(test) { phone.state }
    private var codes = 0
    private var folder: PagedList<Int, FolderPage>? = null
    private var dashboardScreen: DashboardScreen? = null
    private val dashboard get() = dashboardScreen?.state?.value?.open

    init {
        server.whileAnswering = {
            phone.app.leftScreen()
            phone.comeBackAfter(it)
        }
    }

    suspend fun perform(action: String, parameters: JsonObject) {
        fun parameter(name: String) = parameters.getValue(name).text
        when (action) {
            "start" -> phone.app.start()

            "restart" -> {
                forgetScreens()
                phone.restart()
                phone.app.start()
            }

            "connect" -> phone.app.connect(parameter("address"))

            "sign_in" -> signIn(parameter("browser"), parameters["seconds"]?.jsonPrimitive?.int)

            "retry" -> phone.app.retry()

            "refresh" -> phone.app.refresh()

            "lock_after" -> {
                val seconds = parameters.getValue("seconds").jsonPrimitive.intOrNull
                phone.app.lock.change(seconds?.let { LockDelay.entries.single { delay -> delay.seconds == it } })
            }

            "leave" -> phone.leaveFor(parameters.getValue("seconds").jsonPrimitive.int)

            "unlock" -> phone.app.lock.unlock()

            "sign_out" -> {
                forgetScreens()
                phone.app.signOut()
            }

            "open_folder" -> {
                val (id, screens) = parameter("folder") to signedIn()
                screens.openFolder(Tab.DASHBOARDS, id, id)
                val screen = checkNotNull(screens.paths.value.getValue(Tab.DASHBOARDS).last() as? FolderScreen) {
                    "the folder is not shown"
                }
                folder = screen.list
                screen.whileShown()
            }

            "load_more" -> folder?.loadMore() ?: explorer.perform(action, parameters)

            "open_dashboard" -> {
                val screens = signedIn()
                screens.open(Tab.DASHBOARDS, entry(parameter("dashboard"), parameter("folder")))
                val screen = checkNotNull(screens.paths.value.getValue(Tab.DASHBOARDS).last() as? DashboardScreen) {
                    "the dashboard is not shown"
                }
                dashboardScreen = screen
                screen.load()
                phone.settle()
                checkNotNull(dashboard).reload()
            }

            "set_variable" -> checkNotNull(dashboard).setVariable(parameter("name"), parameter("value"))

            else -> check(explorer.perform(action, parameters)) { "unknown action $action" }
        }
        phone.settle()
    }

    private fun signIn(answer: String, seconds: Int?) {
        phone.app.signIn()
        phone.settle()
        val state = phone.openBrowser().substringAfter("&state=").substringBefore("&")
        val callback = "${SignInAttempt.REDIRECT_URI}?state=$state"
        if (seconds != null) {
            check(answer == "approve") { "only an approved sign-in can take time" }
            return phone.leaveFor(seconds, "$callback&code=code-${++codes}")
        }
        when (answer) {
            "approve" -> phone.app.browserAnswered("$callback&code=code-${++codes}")
            "refuse" -> phone.app.browserAnswered("$callback&error=access_denied")
            "close" -> phone.app.browserClosed()
            else -> error("unknown browser answer $answer")
        }
    }

    /** What the user had open belongs to the app before. */
    private fun forgetScreens() {
        folder = null
        dashboardScreen = null
        explorer.leave()
    }

    /** The screens of the installation the user is signed in to. */
    private fun signedIn(): Screens = checkNotNull(phone.state as? AppState.Ready) { "not signed in" }.screens

    /** The entry of a dashboard that the user taps in a folder. */
    private fun entry(id: String, folder: String): DashboardEntry {
        val entry = fields(
            "type" to "authored",
            "id" to id,
            "title" to id,
            "folder_id" to folder,
            "web_path" to "/dashboards/$id",
        ) + mapOf(
            "description" to JsonNull,
            "favorite" to JsonPrimitive(false),
            "template" to JsonPrimitive(true),
            "path" to JsonArray(emptyList()),
        )
        val page = JsonObject(
            mapOf(
                "folder" to JsonNull,
                "breadcrumbs" to JsonArray(emptyList()),
                "folders" to JsonArray(emptyList()),
                "dashboards" to JsonArray(emptyList()),
                "templates" to JsonArray(listOf(JsonObject(entry))),
                "favorites" to JsonArray(emptyList()),
                "next_page" to JsonNull,
            ),
        )
        return FolderPage.decode(page.toString().toByteArray()).templates.single()
    }

    /** What went wrong, on its own screen or under the address field. */
    private fun failure() = when (val state = phone.state) {
        is AppState.Failed -> state.failure
        is AppState.Connect -> (state.problem as? ConnectProblem.CheckFailed)?.failure
        else -> null
    }

    /** What the app shows for one key of an `expect` step. */
    fun value(key: String): JsonElement = when (key) {
        "screen" -> JsonPrimitive(screen())

        "address" -> JsonPrimitive((phone.state as? AppState.Connect)?.input)

        "problem" -> JsonPrimitive(failure()?.problem?.name?.lowercase())

        "notice" -> JsonPrimitive((phone.state as? AppState.SignIn)?.notice?.name?.lowercase())

        "installations" -> texts(phone.app.registry.value?.installations.orEmpty().map { it.displayName })

        "locked" -> JsonPrimitive(phone.app.lock.state.value == AppLock.State.LOCKED)

        "signed_in" -> JsonPrimitive(phone.storage.texts.keys.any { it.startsWith("tokens/") })

        "sent" -> server.takeSent()

        "pages" -> JsonArray(
            checkNotNull(folder).state.value.pages.map { page ->
                texts(page.dashboards.map { it.title })
            },
        )

        "more" -> folder?.let { JsonPrimitive(it.state.value.hasMore) } ?: explorer.value(key)!!

        "variables" -> JsonObject(
            checkNotNull(dashboard).state.value.inputs.variables.mapValues {
                JsonPrimitive(it.value)
            },
        )

        "panels" -> JsonObject(checkNotNull(dashboard).state.value.panels.mapValues { describe(it.value) })

        else -> checkNotNull(explorer.value(key)) { "unknown expectation $key" }
    }

    private fun screen(): String = when (phone.state) {
        AppState.Starting -> "starting"
        is AppState.Connect -> "connect"
        is AppState.Checking -> "checking"
        is AppState.SignIn -> "sign_in"
        is AppState.SigningIn -> "signing_in"
        is AppState.Loading -> "loading"
        is AppState.Ready -> "ready"
        is AppState.SigningOut -> "signing_out"
        is AppState.Failed -> "failed"
    }

    private fun describe(panel: PanelState): JsonElement {
        panel.failure?.let { return fields("failure" to it.toString()) }
        panel.result?.error?.let { return fields("error" to it.code.name.lowercase(), "message" to it.message) }
        (panel.result?.data as? MapData)?.let { map ->
            val notes = PanelView.of(panel, Formats(ZoneOffset.UTC, Locale.ROOT)) { it.toString() }.notes
            return JsonObject(mapOf("layers" to texts(map.layers.map { it.id }), "notes" to texts(notes)))
        }
        val value = panel.result?.data as? PanelData.Value ?: return JsonNull
        return fields("text" to value.text)
    }

    private fun texts(items: List<String>) = JsonArray(items.map(::JsonPrimitive))

    private fun fields(vararg pairs: Pair<String, String>) = JsonObject(
        pairs.toMap().mapValues {
            JsonPrimitive(it.value)
        },
    )
}
