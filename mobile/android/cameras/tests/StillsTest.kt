package com.serviceradar.mobile.cameras

import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.VirtualClock
import com.serviceradar.mobile.dashboards.Answers
import com.serviceradar.mobile.dashboards.signedInSession
import java.io.IOException
import java.time.Instant
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

/** What the shared scenarios do not reach. */
@OptIn(ExperimentalCoroutinesApi::class)
class StillsTest {
    private var requests = 0
    private var inSight = listOf("camera-1")
    private var answer: () -> HttpResponse = { picture("2026-06-12T11:58:00Z") }

    private fun picture(time: String?) =
        HttpResponse(200, listOfNotNull(time?.let { "x-camera-captured-at" to it }).toMap(), byteArrayOf(1))

    private fun TestScope.stills(): Stills {
        val session = signedInSession {
            requests++
            answer()
        }
        val api = CamerasApi(session, Answers(Dispatchers.Unconfined))
        return Stills(api, backgroundScope, VirtualClock(testScheduler))
    }

    /** The user looks at the screen for some [seconds]. */
    private fun TestScope.look(stills: Stills, seconds: Int) = repeat(seconds) {
        testScheduler.advanceTimeBy(1_000)
        stills.see(this, inSight)
        testScheduler.runCurrent()
    }

    private fun Stills.time(camera: String): Instant? = (state.value[camera] as? Still.Picture)?.capturedAt

    @Test
    fun aPictureWithoutItsTimeIsNotShown() = runTest {
        for (time in listOf(null, "yesterday")) {
            answer = { picture(time) }
            val stills = stills()
            look(stills, 1)
            assertEquals(Still.Missing("No picture. The camera did not give one."), stills.state.value["camera-1"])
        }
    }

    @Test
    fun withoutATimeFromTheServerItWaitsAMinute() = runTest {
        for (failure in listOf({ HttpResponse(503, emptyMap(), byteArrayOf()) }, { throw IOException("no route") })) {
            requests = 0
            answer = failure
            val stills = stills()
            look(stills, 58)
            assertEquals(1, requests)
            look(stills, 5)
            assertEquals(2, requests)
        }
    }

    @Test
    fun aServerThatAsksForLessIsLeftAloneForFiveSeconds() = runTest {
        answer = { HttpResponse(429, mapOf("Retry-After" to "1"), byteArrayOf()) }
        val stills = stills()
        look(stills, 5)
        assertEquals(1, requests)
        look(stills, 1)
        assertEquals(2, requests)
    }

    @Test
    fun aServerWithAnErrorIsNotBusy() = runTest {
        answer = { HttpResponse(500, emptyMap(), byteArrayOf()) }
        val stills = stills()
        look(stills, 1)
        assertEquals(Still.Missing("No picture. The camera did not give one."), stills.state.value["camera-1"])
    }

    @Test
    fun aListLoadsNewPicturesAndKeepsTheLastOne() = runTest {
        val stills = stills()
        look(stills, 1)
        answer = { picture("2026-06-12T12:00:00Z") }
        look(stills, 61)
        assertEquals(Instant.parse("2026-06-12T12:00:00Z"), stills.time("camera-1"))
        answer = { HttpResponse(404, mapOf("Retry-After" to "5"), """{"reason":"agent_offline"}""".toByteArray()) }
        look(stills, 61)
        assertEquals("has its time with it", Instant.parse("2026-06-12T12:00:00Z"), stills.time("camera-1"))
    }

    @Test
    fun thePhoneKeepsOnlySomePictures() = runTest {
        val stills = stills()
        val cameras = List(100) { "camera-$it" }
        cameras.chunked(10).forEach { page ->
            inSight = page
            look(stills, 5)
        }
        assertEquals(cameras.takeLast(60).toSet(), stills.state.value.keys)
    }

    @Test
    fun anotherPermissionChangesWhatIsShown() = runTest {
        val stills = stills()
        look(stills, 1)
        stills.isAllowed = false
        assertEquals(
            Still.Missing("No picture. Your account has no permission for live view."),
            stills.state.value["camera-1"],
        )
        stills.isAllowed = true
        look(stills, 1)
        assertEquals(Instant.parse("2026-06-12T11:58:00Z"), stills.time("camera-1"))
    }
}
