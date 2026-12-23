package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.HttpTransport
import java.io.IOException
import java.time.Clock
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.job
import kotlinx.coroutines.test.TestCoroutineScheduler
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle

/** Follows the virtual time of a coroutine test. */
@OptIn(ExperimentalCoroutinesApi::class)
class VirtualClock(private val scheduler: TestCoroutineScheduler) : Clock() {
    override fun instant(): Instant = Instant.ofEpochMilli(scheduler.currentTime)

    override fun getZone(): ZoneId = ZoneOffset.UTC

    override fun withZone(zone: ZoneId): Clock = this
}

/** The app on a phone, with a user who taps and waits. */
@OptIn(ExperimentalCoroutinesApi::class)
class Phone(private val test: TestScope, private val internet: HttpTransport) {
    val storage = MemoryStorage()

    /** While this is set, the map tiles cannot be deleted. */
    var areTilesStuck = false

    /** What happens while the map tiles are being deleted. */
    var whileTilesAreDeleted: suspend () -> Unit = {}

    /** What the clock says that the lock uses, and what the user does when the phone asks for the passcode. */
    var time = DeviceTime("boot-1", 1_000_000)
    var passcodeAnswer = DeviceAuthentication.Answer.PASSED
    val passcodeQuestions = mutableListOf<LockQuestion>()

    /** What happens before the user answers. */
    var whileAsked: () -> Unit = {}

    private var process = newProcess()
    var app = newApp().also { it.lock.returned() }
        private set

    val state: AppState
        get() = app.state.value

    /** Lets everything finish that the app is doing. */
    fun settle(): AppState {
        test.advanceUntilIdle()
        return state
    }

    /**
     * Ends the app's process, with all it was doing, and starts a new one. The system can also do that
     * before the user opens the app.
     */
    suspend fun restart(isOpened: Boolean = true) {
        process.coroutineContext.job.cancelAndJoin()
        process = newProcess()
        app = newApp()
        if (isOpened) app.lock.returned()
    }

    /** The user does something else for some [seconds]. A browser gives its [answer] before the app is back. */
    fun leaveFor(seconds: Int, answer: String? = null) {
        app.leftScreen()
        settle()
        comeBackAfter(seconds, answer)
        settle()
    }

    /** As [leaveFor], for an app that has just left the screen and is still busy. */
    fun comeBackAfter(seconds: Int, answer: String? = null) {
        time = time.copy(millis = time.millis + seconds * 1_000L)
        answer?.let(app::browserAnswered)
        app.lock.returned()
        app.browserClosed()
        app.refresh()
    }

    /** Takes the page the app wants to show, and opens the browser with it. */
    fun openBrowser(): String {
        val page = checkNotNull(app.browserPage.value) { "no page to open in $state" }
        app.browserOpened()
        return page
    }

    /** Adds [host], or opens it when it is saved, and signs in. Returns its id. */
    fun signInTo(host: FakeInstallation): UUID {
        app.connect(host.host)
        settle()
        app.signIn()
        settle()
        app.browserAnswered(host.approve(openBrowser()))
        return checkNotNull((settle() as? AppState.Ready)?.installation?.id) { "$state" }
    }

    /** The context of the test reports a crash of the app, so that the test fails. */
    private fun newProcess() = CoroutineScope(test.coroutineContext + SupervisorJob())

    private fun newApp(): AppModel {
        val lock =
            AppLock(storage.lock, process, { time }) {
                passcodeQuestions += it
                whileAsked()
                passcodeAnswer
            }
        val clock = VirtualClock(test.testScheduler)
        val tiles = MapTileStorage(storage) {
            whileTilesAreDeleted()
            if (areTilesStuck) throw IOException("tiles")
        }
        return AppModel(internet, tiles, process, "Phone", lock, clock, Dispatchers.Unconfined)
    }
}
