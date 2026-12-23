package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.VirtualClock
import com.serviceradar.mobile.dashboards.Answers
import com.serviceradar.mobile.dashboards.signedInSession
import io.kotest.property.Arb
import io.kotest.property.arbitrary.choice
import io.kotest.property.arbitrary.double
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.arbitrary.map
import io.kotest.property.arbitrary.of
import io.kotest.property.checkAll
import kotlin.random.Random
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

/** A user who goes from camera to camera on a network that is slow and changes. */
@OptIn(ExperimentalCoroutinesApi::class)
class LiveCameraPropertyTest {
    private sealed interface Step {
        data class Wait(val millis: Int) : Step

        /** The user sees this many cameras from now on, which is more than a phone may open. */
        data class See(val first: Int, val count: Int) : Step

        data class Retry(val camera: Int) : Step

        /** Something happens to one of the connections. */
        data class Report(val viewer: Int, val event: LiveEvent) : Step

        data class ChangeNetwork(val isMetered: Boolean) : Step

        /** The next requests take so long. */
        data class Slow(val millis: List<Int>) : Step

        /** The answers to the next requests that open something. */
        data class Refuse(val statuses: List<Int>) : Step

        data object SignOut : Step
    }

    private val steps =
        Arb.list(
            Arb.choice(
                Arb.int(1..3_000).map { Step.Wait(it) },
                Arb.int(1..3_000).map { Step.Wait(it) },
                Arb.of(Step.Wait(40_000)),
                Arb.int(0..CAMERAS).map { Step.See(it % 3, it) },
                Arb.int(0..CAMERAS).map { Step.See(it % 3, it) },
                Arb.int(0..<CAMERAS).map { Step.Retry(it) },
                Arb.int(0..3).map { Step.Report(it, LiveEvent.FirstFrame) },
                Arb.int(0..3).map { Step.Report(it, LiveEvent.FirstFrame) },
                Arb.int(0..3).map { Step.Report(it, LiveEvent.Failed) },
                Arb.of(true, false).map { Step.ChangeNetwork(it) },
                Arb.list(Arb.int(0..4_000), 1..6).map { Step.Slow(it) },
                Arb.list(Arb.of(REFUSALS), 1..4).map { Step.Refuse(it) },
                Arb.of(Step.SignOut),
            ),
            1..50,
        )

    /** How often the runs reached the cases this test is about. */
    private val reached = mutableMapOf<String, Int>()

    @Test
    fun theAppStaysWithinItsLimitsAndClosesEverythingOnce() {
        runBlocking {
            checkAll(1_000, steps, Arb.double(0.0..1.0)) { steps, random ->
                runTest { Life(this, FakeRandom(random)).live(steps) }
            }
        }
        val cases = listOf("Live", "Reconnecting", "Ended", "Not opened", "four open", "late", "closed") +
            REFUSALS.map { "$it" }
        assertEquals("$reached", emptyList<String>(), cases.filter { it !in reached })
    }

    private inner class Life(private val test: TestScope, random: Random) {
        private val server = FakeCameraServer()
        private val clock = VirtualClock(test.testScheduler)
        private val media = FakeMedia(test.backgroundScope, clock)
        private val sessions =
            LiveSessions(test.signedInSession(server), Answers(Dispatchers.Unconfined), test.backgroundScope) {}
        private val cameras = List(CAMERAS) { LiveCamera("camera-$it", sessions, media, clock, random) }

        suspend fun live(steps: List<Step>) {
            for (step in steps) {
                take(step)
                cameras.forEach { count(it.state.value.word) }
                if (server.open == 4) count("four open")
                assertEquals("$steps", emptyList<String>(), server.violations)
            }
            if (server.sent.lastOrNull() == "POST /api/camera-relay-sessions") count("late")
            cameras.forEach { it.stop() }
            test.testScheduler.advanceTimeBy(1_000_000)
            assertEquals("$steps", emptyList<String>(), server.violations)
            assertEquals("$steps", 0, server.open)
            assertEquals("$steps", 0, server.relays.sumOf { relay -> relay.viewers.count { it.value } })
            assertEquals("$steps", 0, media.viewers.count { it.closes != 1 })
            if (server.relays.isNotEmpty()) count("closed")
            server.refused.forEach { count("$it") }
        }

        private suspend fun take(step: Step) {
            when (step) {
                is Step.Wait -> test.advanceTimeBy(step.millis.toLong())

                is Step.See -> cameras.forEachIndexed { index, camera ->
                    if (index >= step.first && index < step.first + step.count) camera.start() else camera.stop()
                }

                is Step.Retry -> cameras[step.camera].retry()

                is Step.Report -> media.viewers.filter { it.closes == 0 }.getOrNull(step.viewer)?.report(step.event)

                is Step.ChangeNetwork -> media.changeNetwork(step.isMetered)

                is Step.Slow -> {
                    server.delays.clear()
                    server.delays += step.millis.map { it.toLong() } + 0L
                }

                is Step.Refuse -> {
                    server.refusals.clear()
                    server.refusals += step.statuses
                }

                is Step.SignOut -> sessions.closeAll()
            }
        }

        private fun count(case: String) {
            reached[case] = (reached[case] ?: 0) + 1
        }
    }

    private companion object {
        const val CAMERAS = 6
        val REFUSALS = listOf(403, 404, 409, 429, 500, 503)
    }
}
