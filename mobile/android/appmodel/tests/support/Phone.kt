package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.HttpTransport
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
    private var process = newProcess()
    var app = newApp()
        private set

    val state: AppState
        get() = app.state.value

    /** Lets everything finish that the app is doing. */
    fun settle(): AppState {
        test.advanceUntilIdle()
        return state
    }

    /** Ends the app's process, with all it was doing, and starts a new one. */
    suspend fun restart() {
        process.coroutineContext.job.cancelAndJoin()
        process = newProcess()
        app = newApp()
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

    private fun newApp() =
        AppModel(internet, storage, process, "Phone", VirtualClock(test.testScheduler), Dispatchers.Unconfined)
}
