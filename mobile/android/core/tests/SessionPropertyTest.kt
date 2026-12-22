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
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.job
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Random days in the life of a session, on virtual time, a bad network and a phone that gets locked. */
@OptIn(ExperimentalCoroutinesApi::class)
class SessionPropertyTest {
    private sealed interface Step {
        data class Requests(val count: Int) : Step

        data class Wait(val seconds: Int) : Step

        data class NextRequestFails(val fault: Fault) : Step

        data object DropAccessTokens : Step

        data object LeaveScreen : Step

        data object RestartApp : Step

        data object StorageFails : Step

        data object StorageWorks : Step

        data object SignIn : Step

        data object SignOut : Step

        data object RevokeDevice : Step
    }

    // The short waits land inside a request, the long ones near or after expiry.
    private val steps =
        Arb.list(
            Arb.choice(
                Arb.int(1..5).map { Step.Requests(it) },
                Arb.int(1..5).map { Step.Requests(it) },
                Arb.int(1..5).map { Step.Wait(it) },
                Arb.int(20..310).map { Step.Wait(it) },
                Arb.int(20..310).map { Step.Wait(it) },
                Arb.enum<Fault>().map { Step.NextRequestFails(it) },
                Arb.of(Step.DropAccessTokens, Step.LeaveScreen, Step.RestartApp),
                Arb.of(Step.StorageFails, Step.StorageWorks),
                Arb.of(Step.SignIn, Step.SignIn, Step.SignOut, Step.RevokeDevice),
            ),
            1..40,
        )

    /** How often the sequences reached the cases this test is about. */
    private val reached = mutableMapOf<String, Int>()

    private fun count(case: String, times: Int = 1) {
        reached[case] = (reached[case] ?: 0) + times
    }

    @Test
    fun sessionEndsOnlyWhenTheServerOrTheUserSaysSo() {
        runBlocking { checkAll(1_000, steps) { runTest { Life(this).live(it) } } }

        val cases = listOf("refresh", "retry", "ended by server", "tokens not stored", "signed in", "signed out")
        assertEquals("$reached", emptyList<String>(), cases.filter { (reached[it] ?: 0) == 0 })
    }

    private inner class Life(private val test: TestScope) {
        private val clock = VirtualClock(test.testScheduler)
        private val server = FakeServer(clock)
        private val store = MemoryTokenStore(server.signIn())
        private val callers = mutableListOf<Job>()
        private var app = appScope()
        private var session = session(server, store, app, clock)

        /** Sign-ins and sign-outs so far, and the time when the last one has changed the tokens. */
        private var handovers = 0
        private var settledAt = -1L

        /** The user signed out, or the app lost tokens it could not store. */
        private var mayBeSignedOut = false
        private var completeSignOut = 0

        suspend fun live(steps: List<Step>) {
            server.isStored = store::hasSeen
            steps.forEach { take(it) }

            // Back on a good network and unlocked, the session works, or it has really ended.
            callers.joinAll()
            server.faults.clear()
            store.failing = false
            // Twice the pause: a refresh nobody waits for may still be told to pause.
            delay((2 * FakeServer.PAUSE_SECONDS).seconds)
            if (completeSignOut > 0 && completeSignOut == handovers) {
                assertFalse("signed in after a sign-out", session.isSignedIn())
                assertNull("tokens after a sign-out", store.tokens)
            }
            val failure = request()
            assertTrue("$failure", failure == null || failure is ApiException.SessionEnded)
            if (failure == null) assertNotNull("tokens were not stored", store.tokens)
            assertEquals(emptyList<String>(), server.violations)

            count("refresh", server.refreshRequests)
            count("retry", server.retriesAccepted)
        }

        private suspend fun take(step: Step) {
            when (step) {
                is Step.Requests -> repeat(step.count) { callers += test.launch { request() } }
                is Step.Wait -> delay(step.seconds.seconds)
                is Step.NextRequestFails -> server.faults += step.fault
                Step.DropAccessTokens -> server.dropAccessTokens()
                Step.LeaveScreen -> callers.lastOrNull()?.cancelAndJoin()
                Step.RestartApp -> restartApp()
                Step.StorageFails -> store.failing = true
                Step.StorageWorks -> store.failing = false
                Step.SignIn -> handover { signIn() }
                Step.SignOut -> handover { signOut() }
                Step.RevokeDevice -> server.revokeDevice()
            }
        }

        private fun handover(call: suspend () -> Unit) {
            callers += test.launch { call() }
            // It starts before the next step does.
            test.runCurrent()
        }

        private suspend fun restartApp() {
            callers.forEach { it.cancelAndJoin() }
            app.coroutineContext.job.cancelAndJoin()
            if (server.restartApp() && store.tokens == null) mayBeSignedOut = true
            app = appScope()
            session = session(server, store, app, clock)
        }

        private fun appScope() =
            CoroutineScope(test.backgroundScope.coroutineContext + Job(test.backgroundScope.coroutineContext.job))

        private suspend fun signIn() {
            val handover = ++handovers
            // The answer to the code takes one round trip.
            settledAt = test.currentTime + 2 * FakeServer.ONE_WAY_MILLIS
            val attempt = SignInAttempt.start()
            try {
                session.signIn(attempt, server.approve(attempt.state))
                count("signed in")
            } catch (e: ApiException) {
                when (e) {
                    // The session has the tokens and stores them later.
                    is ApiException.StorageUnavailable -> assertTrue(store.hasFailed)

                    is ApiException.SessionEnded -> {
                        assertTrue("refused", handovers > handover || !server.hasLiveGrant)
                        return
                    }

                    is ApiException.Offline, is ApiException.ServerUnavailable -> return

                    else -> throw e
                }
            }
            // The user can already have signed out again at the same moment.
            if (handover != handovers) return
            mayBeSignedOut = false
            server.saidSessionEnded = false
        }

        private suspend fun signOut() {
            val handover = ++handovers
            settledAt = test.currentTime
            mayBeSignedOut = true
            try {
                session.signOut()
                completeSignOut = handover
                count("signed out")
            } catch (_: ApiException.StorageUnavailable) {
                assertTrue(store.hasFailed)
            }
        }

        /** Returns the failure, or null when the request succeeded. */
        private suspend fun request(): ApiException? {
            val startedAt = test.currentTime
            return try {
                session.get(Bootstrap.PATH)
                null
            } catch (e: ApiException) {
                when (e) {
                    is ApiException.SessionEnded -> {
                        val changedHands = startedAt <= settledAt
                        assertTrue("ended for no reason", server.saidSessionEnded || mayBeSignedOut || changedHands)
                        if (server.saidSessionEnded) count("ended by server")
                    }

                    is ApiException.StorageUnavailable -> {
                        assertTrue(store.hasFailed)
                        count("tokens not stored")
                    }

                    is ApiException.Offline, is ApiException.ServerUnavailable -> Unit

                    // Both access tokens stopped working while the request was on its way.
                    is ApiException.Unexpected -> assertEquals(401, e.status)

                    else -> throw e
                }
                e
            }
        }
    }
}
