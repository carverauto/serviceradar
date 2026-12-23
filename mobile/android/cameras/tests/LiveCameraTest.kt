package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.VirtualClock
import com.serviceradar.mobile.dashboards.Answers
import com.serviceradar.mobile.dashboards.signedInSession
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** What the shared scenarios do not reach. */
@OptIn(ExperimentalCoroutinesApi::class)
class LiveCameraTest {
    private inner class Life(private val test: TestScope) {
        val server = FakeCameraServer()
        private val clock = VirtualClock(test.testScheduler)
        val media = FakeMedia(test.backgroundScope, clock)
        val random = FakeRandom()
        val sessions =
            LiveSessions(
                test.signedInSession("refresh-1", server),
                Answers(Dispatchers.Unconfined),
                test.backgroundScope,
            ) {}
        val camera = camera("camera-1")

        fun camera(id: String) = LiveCamera(id, sessions, media, clock, random)

        fun wait(seconds: Int) = waitMillis(seconds * 1_000L)

        fun waitMillis(millis: Long) {
            test.advanceTimeBy(millis)
            test.runCurrent()
        }

        fun report(event: LiveEvent) {
            media.viewers.last().report(event)
            test.runCurrent()
        }
    }

    private fun life(block: suspend Life.() -> Unit) = runTest { Life(this).block() }

    private fun assertNotOpened(message: String, camera: LiveCamera) =
        assertEquals(LiveState.NotOpened(message), camera.state.value)

    @Test
    fun aRequestThatFailsIsTriedAgainOnlyAfterAConnection() = life {
        server.instead = { if (it.endsWith("/webrtc/session")) server.lost() else null }
        camera.start()
        wait(1)
        assertNotOpened("The camera could not be opened.", camera)
        server.instead = { null }
        camera.retry()
        wait(1)
        report(LiveEvent.Failed)
        server.instead = { server.lost() }
        wait(600)
        assertEquals(LiveState.Reconnecting(isWaiting = true), camera.state.value)
        server.instead = { null }
        wait(30)
        assertEquals(LiveState.Reconnecting(isWaiting = false), camera.state.value)
        report(LiveEvent.FirstFrame)
        assertEquals(LiveState.Live, camera.state.value)
    }

    /** Hundreds of phones that lose the server in one moment must not come back in one moment. */
    @Test
    fun aPauseIsShorterOrLongerByARandomPart() = life {
        camera.start()
        wait(1)
        server.instead = { server.lost() }
        random.next = 0.0
        report(LiveEvent.Failed)
        assertNextTry(after = 700)
        // Counts from the pause after this one, which has begun.
        random.next = 1.0
        assertNextTry(after = 1_400)
        assertNextTry(after = 5_200)
    }

    /** The next try to open the camera comes [after] so many milliseconds, and not one earlier. */
    private fun Life.assertNextTry(after: Long) {
        val before = server.sent.count { it == OPEN }
        waitMillis(after - 1)
        assertEquals(before, server.sent.count { it == OPEN })
        waitMillis(1)
        assertEquals(before + 1, server.sent.count { it == OPEN })
    }

    @Test
    fun aBusyServerIsNotAskedAgainBeforeThereWasAConnection() = life {
        val headers = mapOf("Retry-After" to "5")
        server.instead = { if (it == OPEN) FakeCameraServer.json(503, "{}", headers) else null }
        camera.start()
        wait(60)
        assertNotOpened("The camera could not be opened.", camera)
        assertEquals(1, server.sent.count { it == OPEN })
    }

    /** The pause that a server asked for goes on when the app gives up the relay after 30 seconds. */
    @Test
    fun aBusyServerIsLeftAloneAlsoWhenItsRelayIsGivenUp() = life {
        camera.start()
        wait(1)
        server.questionsUntilReady = 100
        val headers = mapOf("Retry-After" to "60")
        server.instead = { if (it.startsWith("GET")) FakeCameraServer.json(503, "{}", headers) else null }
        report(LiveEvent.Failed)
        // The second relay opens after a second, and the first question about it is half a second later.
        waitMillis(61_499)
        assertEquals(2, server.relays.size)
        waitMillis(1)
        assertEquals(3, server.relays.size)
    }

    @Test
    fun whatABusyServerAskedForOnlyGetsLonger() = life {
        camera.start()
        wait(1)
        val headers = mapOf("Retry-After" to "10")
        server.instead = { if (it == OPEN) FakeCameraServer.json(503, "{}", headers) else null }
        random.next = 0.0
        report(LiveEvent.Failed)
        assertNextTry(after = 700)
        assertNextTry(after = 13_000)
    }

    /** The app gets a new token for the request that finds the old one refused. */
    @Test
    fun aServerThatIsBusyWithTokensDoesNotEndTheWait() = life {
        val headers = mapOf("Retry-After" to "3")
        server.instead = {
            when {
                "token" in it -> FakeCameraServer.json(503, "{}", headers)
                it.endsWith("/webrtc/session") -> FakeCameraServer.json(401, "{}")
                else -> null
            }
        }
        camera.start()
        wait(1)
        assertEquals(LiveState.Connecting, camera.state.value)
        server.instead = { null }
        wait(3)
        assertEquals(1, media.viewers.size)
    }

    /** The user goes from one network to another while the app still waits for an answer on the old one. */
    @Test
    fun anotherNetworkDuringATryIsUsedAfterASecond() = life {
        camera.start()
        wait(1)
        server.instead = { server.lost() }
        report(LiveEvent.Failed)
        wait(31)
        server.instead = { null }
        server.questionsUntilReady = 100
        wait(30)
        assertEquals(LiveState.Reconnecting(isWaiting = false), camera.state.value)
        server.questionsUntilReady = 0
        media.changeNetwork(isMetered = false)
        waitMillis(999)
        assertEquals(LiveState.Reconnecting(isWaiting = true), camera.state.value)
        waitMillis(1)
        report(LiveEvent.FirstFrame)
        assertEquals(LiveState.Live, camera.state.value)
    }

    /** A phone decodes four pictures. The next camera waits for its turn, however long that takes. */
    @Test
    fun aFifthCameraWaitsForRoom() = life {
        val others = List(4) { camera("other-$it") }
        others.forEach { it.start() }
        wait(1)
        media.viewers.forEach { it.report(LiveEvent.FirstFrame) }
        camera.start()
        wait(60)
        assertEquals(LiveState.Connecting, camera.state.value)
        assertEquals(4, server.relays.size)
        others.first().stop()
        wait(1)
        report(LiveEvent.FirstFrame)
        assertEquals(LiveState.Live, camera.state.value)
        assertEquals(emptyList<String>(), server.violations)
    }

    @Test
    fun anotherNetworkBeforeThePictureConnectsAgain() = life {
        camera.start()
        wait(1)
        media.changeNetwork(isMetered = true)
        wait(0)
        assertEquals(LiveState.Reconnecting(isWaiting = true), camera.state.value)
        wait(2)
        report(LiveEvent.FirstFrame)
        assertEquals(LiveState.Live, camera.state.value)
        assertTrue(server.bodies.last { "tile" in it }.contains(""""tile":{"width":640,"height":360}"""))
    }

    @Test
    fun aMeteredNetworkGetsASmallPictureOfTheSameShape() = life {
        media.changeNetwork(isMetered = true)
        val sizes =
            listOf(
                Tile(320, 180) to """"width":320,"height":180""",
                Tile(720, 1080) to """"width":240,"height":360""",
            )
        for ((tile, expected) in sizes) {
            camera.tile = tile
            camera.start()
            wait(1)
            assertTrue(server.bodies.last { "tile" in it }.contains(expected))
            camera.stop()
            wait(1)
        }
    }

    @Test
    fun aConnectionWithoutAPictureEnds() = life {
        camera.start()
        wait(29)
        assertEquals(LiveState.Connecting, camera.state.value)
        wait(2)
        assertNotOpened("The camera did not answer in time.", camera)
        assertEquals(0, server.open)
    }

    @Test
    fun theReasonOfTheServerIsShown() = life {
        val answers = listOf(
            """{"error":"camera_retired","message":"camera was retired"}""" to "camera was retired",
            """{"error":"agent_offline","message":"assigned agent is offline"}""" to
                "The agent of this camera is offline.",
            """{"error":"relay_session_unavailable"}""" to "The camera could not be opened.",
        )
        for ((answer, expected) in answers) {
            server.instead = { if (it == OPEN) FakeCameraServer.json(409, answer) else null }
            val camera = camera("camera-1")
            camera.start()
            wait(0)
            assertNotOpened(expected, camera)
        }
    }

    @Test
    fun aRelayThatFailsSaysWhy() = life {
        val relay = """{"data":{"id":"relay-0","playback_state":"failed","failure_reason":"agent_offline"}}"""
        server.questionsUntilReady = 100
        server.instead = { if (it.endsWith("/relay-0")) FakeCameraServer.json(200, relay) else null }
        camera.start()
        wait(1)
        assertNotOpened("The agent of this camera is offline.", camera)
        assertEquals(0, server.open)
    }

    @Test
    fun aLostQuestionDoesNotEndTheWait() = life {
        server.questionsUntilReady = 3
        var lost = 2
        server.instead = { if (it.startsWith("GET /api/camera-relay") && lost-- > 0) server.lost() else null }
        camera.start()
        wait(10)
        assertEquals(1, media.viewers.size)
        assertEquals(LiveState.Connecting, camera.state.value)
    }

    @Test
    fun aPhoneThatCannotShowVideoClosesTheSession() = life {
        media.isBroken = true
        camera.start()
        wait(1)
        assertNotOpened("The camera could not be opened.", camera)
        assertEquals(0, server.open)
        assertEquals(emptyList<String>(), server.violations)
    }

    @Test
    fun theCameraOpensAgainOnlyAfterItIsClosed() = life {
        camera.start()
        wait(1)
        server.delays += 3_000L
        camera.stop()
        camera.start()
        wait(1)
        assertEquals("the close is still on its way", 1, server.sent.count { it == OPEN })
        wait(40)
        assertEquals(2, server.sent.count { it == OPEN })
        assertEquals(emptyList<String>(), server.violations)
    }

    @Test
    fun manyCandidatesGoInSeveralRequests() = life {
        media.candidates = 70
        camera.start()
        wait(1)
        val sizes = server.bodies.filter { "candidates" in it }
            .map { Json.parseToJsonElement(it).jsonObject.getValue("candidates").jsonArray.size }
        assertEquals(listOf(32, 32, 6), sizes)
    }

    @Test
    fun aPictureEndsTheQuestionsForMoreCandidates() = life {
        server.instead = {
            val more = """{"data":{"ice_gathering_state":"gathering"}}"""
            if (it.startsWith("GET") && "webrtc" in it) FakeCameraServer.json(200, more) else null
        }
        camera.start()
        wait(3)
        report(LiveEvent.FirstFrame)
        val before = server.sent.size
        wait(60)
        assertEquals(before, server.sent.size)
    }

    @Test
    fun signingOutDoesNotWaitForAServerThatIsGone() = runTest {
        val life = Life(this)
        life.camera.start()
        life.wait(1)
        life.server.delays += 1_000_000L
        val before = testScheduler.currentTime
        life.sessions.closeAll()
        assertTrue("${testScheduler.currentTime - before}", testScheduler.currentTime - before <= 5_000)
        assertNull(life.camera.viewer.value)
    }

    private companion object {
        const val OPEN = "POST /api/camera-relay-sessions"
    }
}
