package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.screens.CameraScreen
import com.serviceradar.mobile.cameras.Camera
import com.serviceradar.mobile.cameras.FakeCameraServer
import com.serviceradar.mobile.cameras.FakeMedia
import com.serviceradar.mobile.cameras.LiveEvent
import com.serviceradar.mobile.cameras.LiveState
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.dashboards.view.RowView
import java.net.URI
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

/** When live cameras end that no scenario is about. */
@OptIn(ExperimentalCoroutinesApi::class)
class CameraScreensTest {
    private val cameras = FakeCameraServer()
    private val host = FakeInstallation("host01.example.com").apply {
        features = """{"id":"cameras","available":true},{"id":"camera_live_view","available":true}"""
        permissions = listOf("devices.cameras.recordings.view")
    }
    private val other = FakeInstallation("host02.example.com")

    private inner class Life(private val test: TestScope, isWatching: Boolean = true) {
        private val internet = FakeInternet(host, other)
        private val transport = HttpTransport {
            if (URI(it.url).path.startsWith("/api/camera-")) cameras.send(it) else internet.send(it)
        }
        val media = FakeMedia(test.backgroundScope, VirtualClock(test.testScheduler))
        val phone = Phone(test, transport, media)
        val screen: CameraScreen
        private val visible: Job

        init {
            phone.app.start()
            phone.settle()
            phone.signInTo(host)
            val screens = (phone.state as AppState.Ready).screens
            screens.openCamera(Tab.CAMERAS, Camera("camera-1", null, RowView("SITE01 entrance"), emptyMap()))
            screen = screens.paths.value.getValue(Tab.CAMERAS).last() as CameraScreen
            visible = test.backgroundScope.launch { screen.whileShown() }
            if (isWatching) seePicture()
        }

        fun wait(seconds: Int) = test.advanceTimeBy(seconds * 1_000L)

        fun seePicture() {
            wait(5)
            media.viewers.last().report(LiveEvent.FirstFrame)
            wait(1)
            assertEquals(LiveState.Live, screen.live?.state?.value)
        }

        /** The app is no longer on the screen of the phone. */
        fun leave() {
            phone.app.leftScreen()
            visible.cancel()
            wait(5)
        }
    }

    @Test
    fun aLiveCameraIsClosedWhileTheAppIsLocked() = runTest {
        val life = Life(this)
        life.phone.app.lock.change(LockDelay.entries.single { it.seconds == 0 })
        life.wait(5)
        life.leave()
        assertEquals(AppLock.State.AWAY, life.phone.app.lock.state.value)
        assertEquals(0, cameras.open)
        assertEquals(emptyList<String>(), cameras.violations)
    }

    /** Nothing is sent while the user watches, so the closing requests are the first that need a new token. */
    @Test
    fun aLiveCameraIsClosedWhileTheAppIsLockedAndItsTokenIsOld() = runTest {
        host.tokenSeconds = 3_600
        val life = Life(this)
        life.phone.app.lock.change(LockDelay.AT_ONCE)
        life.wait(host.tokenSeconds)
        life.leave()
        assertEquals(AppLock.State.AWAY, life.phone.app.lock.state.value)
        assertEquals(0, cameras.open)
        assertEquals(emptyList<String>(), cameras.violations)
    }

    /** The server has opened the relay, and the app waits for a new token to go on. */
    @Test
    fun aCameraThatOpensWhileTheUserLeavesIsClosed() = runTest {
        // It works for ten seconds, because the app gets a new one a minute early.
        host.tokenSeconds = 70
        cameras.delays += listOf(6_000, 0)
        val life = Life(this, isWatching = false)
        life.phone.app.lock.change(LockDelay.AT_ONCE)
        life.wait(14)
        assertEquals("/oauth/token", host.paths.last())
        assertEquals(1, cameras.open)
        life.leave()
        assertEquals(AppLock.State.AWAY, life.phone.app.lock.state.value)
        assertEquals(0, cameras.open)
        assertEquals(emptyList<String>(), cameras.violations)
    }

    /** The picture is over other apps when its connection fails. */
    @Test
    fun noLiveCameraOpensWhileTheAppIsLocked() = runTest {
        val life = Life(this)
        life.phone.app.lock.change(LockDelay.AT_ONCE)
        life.wait(5)
        life.phone.app.leftScreen()
        life.media.viewers.last().report(LiveEvent.Failed)
        life.wait(60)
        assertEquals(AppLock.State.AWAY, life.phone.app.lock.state.value)
        assertEquals("only the first one", 1, cameras.relays.size)
        life.phone.app.lock.returned()
        life.phone.app.lock.unlock()
        life.wait(1)
        assertEquals(1, cameras.open)
        life.leave()
        assertEquals(0, cameras.open)
        assertEquals(emptyList<String>(), cameras.violations)
    }

    @Test
    fun anotherInstallationEndsTheLiveCamera() = runTest {
        val life = Life(this)
        life.phone.app.addInstallation()
        life.phone.signInTo(other)
        assertEquals(0, cameras.open)
        assertEquals(emptyList<String>(), cameras.violations)
    }

    @Test
    fun recordingsEndTheLiveCameraUntilTheUserIsBack() = runTest {
        val life = Life(this)
        life.screen.show(CameraScreen.Part.RECORDINGS)
        life.wait(5)
        assertEquals(0, cameras.open)
        life.screen.show(CameraScreen.Part.LIVE)
        life.seePicture()
        assertEquals(1, cameras.open)
        life.leave()
    }
}
