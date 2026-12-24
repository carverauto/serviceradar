package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.dashboards.DashboardType
import com.serviceradar.mobile.explore.AlertAction
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** Requests that are under way when the user leaves an app with a lock. The server gets one a second later. */
@OptIn(ExperimentalCoroutinesApi::class)
class LockedRequestsTest {
    private val host = FakeInstallation("host01.example.com")

    private fun TestScope.signedInPhone(delay: LockDelay?): Phone {
        val phone = Phone(this, FakeInternet(host))
        phone.app.start()
        phone.settle()
        phone.signInTo(host)
        lock(phone, delay)
        return phone
    }

    private fun lock(phone: Phone, delay: LockDelay?) {
        phone.app.lock.change(delay)
        phone.settle()
        assertEquals(delay, phone.app.lock.delay.value)
        host.paths.clear()
    }

    /** The user leaves when the app has sent its request, and before the server has it. */
    private fun TestScope.leave(phone: Phone) {
        // The app reads its storage first, which takes some time too.
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS / 2)
        assertEquals(emptyList<String>(), host.paths)
        phone.app.leftScreen()
        phone.settle()
    }

    private fun comeBackLocked(phone: Phone) {
        phone.comeBackAfter(0)
        phone.settle()
        assertEquals(AppLock.State.LOCKED, phone.app.lock.state.value)
    }

    @Test
    fun aRefreshEndsWithTheAppAndIsAskedAgainAfterTheUnlock() = runTest {
        val phone = signedInPhone(LockDelay.AT_ONCE)
        phone.app.refresh()
        leave(phone)
        comeBackLocked(phone)
        assertEquals(emptyList<String>(), host.paths)

        phone.app.lock.unlock()
        phone.settle()
        assertEquals(listOf("/api/mobile/v1/bootstrap"), host.paths)
    }

    /** The user has confirmed it, and nobody asks them again. */
    @Test
    fun whatTheUserHasDoneGoesOn() = runTest {
        val phone = signedInPhone(LockDelay.AT_ONCE)
        val screens = (phone.state as AppState.Ready).screens
        screens.setFavorite(DashboardType.AUTHORED, "d-2", true)
        screens.changeAlert("a-1", "Disk full", AlertAction.Acknowledge)
        leave(phone)
        comeBackLocked(phone)
        val actions = listOf("/api/mobile/v1/alerts/a-1/acknowledge", "/api/mobile/v1/dashboards/favorite")
        assertEquals(actions, host.paths.sorted())

        phone.app.lock.unlock()
        phone.settle()
        assertEquals(actions, (host.paths - "/api/mobile/v1/bootstrap").sorted())
    }

    /** The server takes a code once, so a lost answer would end the sign-in. */
    @Test
    fun newTokensAreStoredAlthoughTheAppIsLocked() = runTest {
        val phone = Phone(this, FakeInternet(host))
        phone.app.start()
        phone.settle()
        phone.app.connect(host.host)
        phone.settle()
        lock(phone, LockDelay.AT_ONCE)
        phone.app.signIn()
        phone.settle()
        phone.app.browserAnswered(host.approve(phone.openBrowser()))
        leave(phone)
        comeBackLocked(phone)
        assertEquals(listOf("/oauth/token"), host.paths)

        phone.app.lock.unlock()
        assertTrue("${phone.state}", phone.settle() is AppState.Ready)
        assertEquals(1, host.sessions)
    }

    @Test
    fun anAppWithoutALockGoesOnAsking() = runTest {
        val phone = signedInPhone(null)
        phone.app.refresh()
        leave(phone)
        assertEquals(listOf("/api/mobile/v1/bootstrap"), host.paths)
    }
}
