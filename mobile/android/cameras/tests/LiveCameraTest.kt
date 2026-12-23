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
        val sessions = LiveSessions(test.signedInSession(server), Answers(Dispatchers.Unconfined), test.backgroundScope)
        val camera = camera("camera-1")

        fun camera(id: String) = LiveCamera(id, sessions, media, clock)

        fun wait(seconds: Int) {
            test.advanceTimeBy(seconds * 1_000L)
            test.runCurrent()
        }

        fun report(event: LiveEvent) {
            media.viewers.last().report(event)
            test.runCurrent()
        }
    }

    private fun life(block: suspend Life.() -> Unit) = runTest { Life(this).block() }

    private fun assertEnded(message: String, camera: LiveCamera) =
        assertEquals(LiveState.Ended(message), camera.state.value)

    @Test
    fun aRequestThatFailsIsTriedAgainOnlyAfterAConnection() = life {
        server.instead = { if (it.endsWith("/webrtc/session")) server.lost() else null }
        camera.start()
        wait(1)
        assertEnded("The camera could not be opened.", camera)
        server.instead = { null }
        camera.retry()
        wait(1)
        report(LiveEvent.Failed)
        server.instead = { server.lost() }
        wait(6)
        assertEquals(LiveState.Reconnecting, camera.state.value)
        wait(2)
        assertEnded("The connection was lost.", camera)
    }

    @Test
    fun anotherNetworkBeforeThePictureConnectsAgain() = life {
        camera.start()
        wait(1)
        media.changeNetwork(isMetered = true)
        wait(0)
        assertEquals(LiveState.Reconnecting, camera.state.value)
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
        assertEnded("The camera did not answer in time.", camera)
        assertEquals(0, server.open)
    }

    @Test
    fun theReasonOfTheServerIsShown() = life {
        val answers = listOf(
            """{"error":"camera_retired","message":"camera was retired"}""" to "camera was retired",
            """{"error":"agent_offline","message":"assigned agent is offline"}""" to
                "The agent of this camera is offline.",
            """{"error":"live_budget_exhausted"}""" to
                "You are already watching as many live cameras as you are allowed. Close one to open another.",
            """{"error":"relay_session_unavailable"}""" to "The camera could not be opened.",
        )
        for ((answer, expected) in answers) {
            server.instead = { if (it == OPEN) FakeCameraServer.json(409, answer) else null }
            val camera = camera("camera-1")
            camera.start()
            wait(0)
            assertEnded(expected, camera)
        }
    }

    @Test
    fun aRelayThatFailsSaysWhy() = life {
        val relay = """{"data":{"id":"relay-0","playback_state":"failed","failure_reason":"agent_offline"}}"""
        server.questionsUntilReady = 100
        server.instead = { if (it.endsWith("/relay-0")) FakeCameraServer.json(200, relay) else null }
        camera.start()
        wait(1)
        assertEnded("The agent of this camera is offline.", camera)
        assertEquals(0, server.open)
    }

    @Test
    fun aLostQuestionDoesNotEndTheWait() = life {
        server.questionsUntilReady = 3
        var lost = 2
        server.instead = { if (it.startsWith("GET /api/camera-relay") && lost-- > 0) server.lost() else null }
        camera.start()
        wait(5)
        assertEquals(1, media.viewers.size)
        assertEquals(LiveState.Connecting, camera.state.value)
    }

    @Test
    fun aPhoneThatCannotShowVideoClosesTheSession() = life {
        media.isBroken = true
        camera.start()
        wait(1)
        assertEnded("The camera could not be opened.", camera)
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
