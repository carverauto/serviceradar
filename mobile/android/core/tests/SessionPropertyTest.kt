package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.FakeServer.Fault
import io.kotest.property.Arb
import io.kotest.property.arbitrary.choice
import io.kotest.property.arbitrary.enum
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.arbitrary.map
import io.kotest.property.arbitrary.of
import io.kotest.property.checkAll
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.job
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Random days in the life of a session, on virtual time and a bad network. */
class SessionPropertyTest {
    private sealed interface Step {
        data class Requests(val count: Int) : Step

        data class Wait(val seconds: Int) : Step

        data class NextRequestFails(val fault: Fault) : Step

        data object DropAccessTokens : Step

        data object LeaveScreen : Step

        data object RestartApp : Step
    }

    // The short waits land inside a request, the long ones near or after expiry.
    private val steps =
        Arb.list(
            Arb.choice(
                Arb.int(1..5).map { Step.Requests(it) },
                Arb.int(1..5).map { Step.Wait(it) },
                Arb.int(20..310).map { Step.Wait(it) },
                Arb.enum<Fault>().map { Step.NextRequestFails(it) },
                Arb.of(Step.DropAccessTokens, Step.LeaveScreen, Step.RestartApp),
            ),
            1..40,
        )

    private var refreshes = 0
    private var retriesAccepted = 0
    private var sessionsEnded = 0

    @Test
    fun sessionEndsOnlyWhenTheServerSaysSo() {
        runBlocking { checkAll(1_000, steps) { live(it) } }

        // The sequences must reach the cases this test is about.
        assertTrue("refreshes: $refreshes", refreshes > 0)
        assertTrue("retries with the previous token: $retriesAccepted", retriesAccepted > 0)
        assertTrue("sessions ended: $sessionsEnded", sessionsEnded > 0)
    }

    private fun live(steps: List<Step>) = runTest {
        val clock = VirtualClock(testScheduler)
        val server = FakeServer(clock)
        val store = MemoryTokenStore(server.signIn())
        server.isStored = store::hasSeen
        val callers = mutableListOf<Job>()
        var app = appScope()
        var session = session(server, store, app, clock)

        for (step in steps) {
            when (step) {
                is Step.Requests -> repeat(step.count) { callers += launch { request(session, server) } }
                is Step.Wait -> delay(step.seconds.seconds)
                is Step.NextRequestFails -> server.faults += step.fault
                Step.DropAccessTokens -> server.dropAccessTokens()
                Step.LeaveScreen -> callers.lastOrNull()?.cancelAndJoin()
                Step.RestartApp -> {
                    callers.forEach { it.cancelAndJoin() }
                    app.coroutineContext.job.cancelAndJoin()
                    app = appScope()
                    session = session(server, store, app, clock)
                }
            }
        }
        callers.joinAll()

        // Back on a good network the session works, or the server has ended it.
        server.faults.clear()
        if (request(session, server) != null) assertTrue(server.saidSessionEnded)
        if (!server.saidSessionEnded) assertNotNull("tokens were lost", store.tokens)
        assertEquals(emptyList<String>(), server.violations)

        refreshes += server.refreshRequests
        retriesAccepted += server.retriesAccepted
        if (server.saidSessionEnded) sessionsEnded++
    }

    private fun TestScope.appScope() =
        CoroutineScope(backgroundScope.coroutineContext + Job(backgroundScope.coroutineContext.job))

    /** Returns the failure, or null when the request succeeded. */
    private suspend fun request(session: Session, server: FakeServer): ApiException? =
        try {
            session.get(Bootstrap.PATH)
            null
        } catch (e: ApiException) {
            when (e) {
                is ApiException.SessionEnded -> assertTrue("ended without the server", server.saidSessionEnded)
                is ApiException.Offline, is ApiException.ServerUnavailable -> Unit
                // Both access tokens were dropped while the request was on its way.
                is ApiException.Unexpected -> assertEquals(401, e.status)
                is ApiException.Forbidden, is ApiException.NotFound -> throw e
            }
            e
        }
}
