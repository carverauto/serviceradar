package com.serviceradar.mobile.appmodel.parity

import com.serviceradar.mobile.appmodel.AppLock
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.ConnectProblem
import com.serviceradar.mobile.appmodel.LockDelay
import com.serviceradar.mobile.appmodel.Phone
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.core.SignInAttempt
import com.serviceradar.mobile.dashboards.DashboardsApi
import com.serviceradar.mobile.dashboards.FolderPage
import com.serviceradar.mobile.dashboards.OpenDashboard
import com.serviceradar.mobile.dashboards.PagedList
import com.serviceradar.mobile.dashboards.PanelData
import com.serviceradar.mobile.dashboards.PanelState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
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
    private val screens = CoroutineScope(test.coroutineContext + SupervisorJob())
    private val explorer = ScenarioScreens(test) { phone.state }
    private var codes = 0
    private var folder: PagedList<Int, FolderPage>? = null
    private var dashboard: OpenDashboard? = null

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
                explorer.leave()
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
                explorer.leave()
                phone.app.signOut()
            }

            "open_folder" -> {
                val (id, api) = parameter("folder") to dashboards()
                folder = PagedList<Int, FolderPage>(screens).apply { open { api.folder(id, it ?: 0) } }
            }

            "load_more" -> folder?.loadMore() ?: explorer.perform(action, parameters)

            "open_dashboard" -> {
                val api = dashboards()
                val found = api.dashboard(parameter("dashboard"), parameter("folder"))
                dashboard = OpenDashboard(found, api, screens).apply { reload() }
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

    /** The dashboards of the installation the user is signed in to. */
    private fun dashboards() = DashboardsApi((phone.state as AppState.Ready).session, Dispatchers.Unconfined)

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
