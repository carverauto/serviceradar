package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.DeviceAuthentication.Answer
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The lock on its own. What it keeps back is in the scenario `app_lock.json`. */
class AppLockTest {
    private val host = FakeInstallation("host01.example.com")

    private fun TestScope.phone(delay: LockDelay?): Phone {
        val phone = Phone(this, FakeInternet(host))
        phone.app.start()
        phone.settle()
        phone.app.lock.change(delay)
        phone.settle()
        assertEquals(delay, phone.app.lock.delay.value)
        return phone
    }

    private val Phone.isLocked: Boolean
        get() {
            settle()
            return app.lock.state.value == AppLock.State.LOCKED
        }

    @Test
    fun aRestartDoesNotHideHowLongTheAppWasAway() = runTest {
        for ((seconds, isLocked) in listOf(299 to false, 300 to true)) {
            val phone = phone(LockDelay.FIVE_MINUTES)
            phone.app.leftScreen()
            phone.settle()
            phone.time = phone.time.copy(millis = phone.time.millis + seconds * 1_000L)
            phone.restart()
            assertEquals("$seconds s", isLocked, phone.isLocked)
            assertEquals(LockDelay.FIVE_MINUTES, phone.app.lock.delay.value)
        }
    }

    @Test
    fun aRestartOfThePhoneLocks() = runTest {
        val phone = phone(LockDelay.FIFTEEN_MINUTES)
        phone.app.leftScreen()
        phone.settle()
        phone.time = phone.time.copy(boot = "boot-2")
        phone.restart()
        assertTrue(phone.isLocked)
    }

    @Test
    fun anAppThatEndedOnTheScreenIsLocked() = runTest {
        val phone = phone(LockDelay.FIFTEEN_MINUTES)
        // The time of an earlier leave does not count any more.
        phone.leaveFor(1)
        assertTrue(!phone.isLocked)
        phone.restart()
        assertTrue(phone.isLocked)
    }

    @Test
    fun anAppTheSystemStartedEarlyDecidesWhenTheUserOpensIt() = runTest {
        val phone = phone(LockDelay.FIVE_MINUTES)
        phone.app.leftScreen()
        phone.settle()
        phone.time = phone.time.copy(millis = phone.time.millis + 60_000)
        phone.restart(isOpened = false)
        phone.settle()
        phone.time = phone.time.copy(millis = phone.time.millis + 300_000)
        phone.app.lock.returned()
        assertTrue(phone.isLocked)
    }

    /** The PIN page can cover the app, and the user can leave while the phone still answers. */
    @Test
    fun aPassedQuestionDoesNotKeepAnAppOpenThatIsOffTheScreen() = runTest {
        for ((seconds, isLocked) in listOf(1 to false, 3_600 to true)) {
            val phone = phone(LockDelay.AT_ONCE)
            phone.leaveFor(1)
            phone.whileAsked = phone.app::leftScreen
            phone.app.lock.unlock()
            phone.settle()
            assertEquals(AppLock.State.AWAY, phone.app.lock.state.value)
            phone.time = phone.time.copy(millis = phone.time.millis + seconds * 1_000L)
            phone.app.lock.returned()
            assertEquals("$seconds s", isLocked, phone.isLocked)
        }
    }

    @Test
    fun aLockSwitchedOffStaysOffWhenTheQuestionCoversTheApp() = runTest {
        val phone = phone(LockDelay.ONE_MINUTE)
        phone.whileAsked = phone.app::leftScreen
        phone.app.lock.change(null)
        phone.settle()
        phone.time = phone.time.copy(millis = phone.time.millis + 3_600_000)
        phone.app.lock.returned()
        phone.settle()
        assertEquals(AppLock.State.OPEN, phone.app.lock.state.value)
    }

    /** Android tells a screen that it is shown again before the locked screen has replaced it. */
    @Test
    fun aScreenSendsNothingWhileTheAppIsLocked() = runTest {
        val phone = phone(null)
        phone.signInTo(host)
        phone.app.lock.change(LockDelay.AT_ONCE)
        phone.settle()
        phone.leaveFor(1)
        val sent = host.paths.size
        val screen = (phone.state as AppState.Ready).screens.paths.value.getValue(Tab.DASHBOARDS).single()
        val shown = launch { screen.whileShown() }
        assertTrue(phone.isLocked)
        assertEquals(sent, host.paths.size)

        phone.app.lock.unlock()
        phone.settle()
        assertTrue(host.paths.drop(sent).any { "/dashboards" in it })
        shown.cancel()
    }

    @Test
    fun onlyTheOwnerOfThePhoneChangesTheLock() = runTest {
        for (before in listOf(null, LockDelay.ONE_MINUTE)) {
            val phone = phone(before)
            phone.passcodeAnswer = Answer.REFUSED
            for (delay in listOf(null, LockDelay.FIFTEEN_MINUTES)) phone.app.lock.change(delay)
            phone.settle()
            assertEquals(before, phone.app.lock.delay.value)
            assertEquals(LockQuestion.CHANGE, phone.passcodeQuestions.last())
        }
    }

    @Test
    fun aPhoneWithoutAPasscodeStaysLockedAndSaysWhy() = runTest {
        val phone = phone(LockDelay.AT_ONCE)
        phone.leaveFor(1)
        phone.passcodeAnswer = Answer.NO_PASSCODE
        phone.app.lock.unlock()
        assertTrue(phone.isLocked)
        assertEquals(LockProblem.NO_PASSCODE, phone.app.lock.problem.value)

        phone.passcodeAnswer = Answer.PASSED
        phone.app.lock.unlock()
        assertTrue(!phone.isLocked)
        assertNull(phone.app.lock.problem.value)
    }

    @Test
    fun aLockedAppAsksByItselfOnlyOnce() = runTest {
        val phone = phone(LockDelay.AT_ONCE)
        phone.passcodeQuestions.clear()
        phone.passcodeAnswer = Answer.REFUSED
        repeat(2) {
            phone.leaveFor(1)
            phone.app.lock.shown()
            phone.settle()
            // The question is gone, so the locked screen is in front again.
            phone.app.lock.shown()
            assertTrue(phone.isLocked)
            phone.app.lock.unlock()
            phone.settle()
        }
        // The app was locked all the time, so the second return is not a new lock.
        assertEquals(List(3) { LockQuestion.UNLOCK }, phone.passcodeQuestions)
    }

    @Test
    fun aSignInInTheBrowserGetsSomeMinutes() = runTest {
        val phone = phone(LockDelay.AT_ONCE)
        phone.app.connect(host.host)
        phone.settle()
        phone.app.signIn()
        phone.settle()
        phone.leaveFor(299, host.approve(phone.openBrowser()))
        assertTrue(!phone.isLocked)
        assertTrue(phone.state is AppState.Ready)
    }

    @Test
    fun aDamagedSettingLocks() = runTest {
        for (text in listOf("", "{}", """{"delay_seconds":7}""", """{"delay_seconds":60,"open_until":{}}""")) {
            val phone = phone(LockDelay.ONE_MINUTE)
            phone.storage.lock.write(text.toByteArray())
            phone.restart()
            assertTrue(text, phone.isLocked)
        }
    }

    @Test
    fun aSettingThatCannotBeReadLocksAndIsNotLost() = runTest {
        val phone = phone(LockDelay.FIFTEEN_MINUTES)
        phone.storage.isLockUnreadable = true
        phone.restart()
        assertTrue(phone.isLocked)
        phone.app.lock.unlock()
        assertTrue(!phone.isLocked)

        phone.storage.isLockUnreadable = false
        phone.leaveFor(1)
        assertTrue(phone.isLocked)
        phone.app.lock.unlock()
        phone.settle()
        assertEquals(LockDelay.FIFTEEN_MINUTES, phone.app.lock.delay.value)
    }

    @Test
    fun aSettingThatCannotBeSavedDoesNotCount() = runTest {
        for (before in listOf(null, LockDelay.ONE_MINUTE)) {
            val phone = phone(before)
            phone.storage.isReadOnly = true
            phone.app.lock.change(if (before == null) LockDelay.AT_ONCE else null)
            phone.settle()
            assertEquals(before, phone.app.lock.delay.value)
            assertEquals(LockProblem.NOT_SAVED, phone.app.lock.problem.value)
        }
    }

    @Test
    fun aSettingThatCannotBeSavedIsStillShownWhenTheQuestionCoveredTheApp() = runTest {
        val phone = phone(LockDelay.ONE_MINUTE)
        phone.storage.isReadOnly = true
        phone.whileAsked = phone.app::leftScreen
        phone.app.lock.change(LockDelay.FIFTEEN_MINUTES)
        phone.settle()
        phone.time = phone.time.copy(millis = phone.time.millis + 1_000)
        phone.app.lock.returned()
        phone.settle()
        assertEquals(AppLock.State.OPEN, phone.app.lock.state.value)
        assertEquals(LockDelay.ONE_MINUTE, phone.app.lock.delay.value)
        assertEquals(LockProblem.NOT_SAVED, phone.app.lock.problem.value)
    }

    /** The setting is in the list of installations, which a phone without any does not have. */
    @Test
    fun removingTheLastInstallationSwitchesTheLockOff() = runTest {
        val other = FakeInstallation("host02.example.com")
        val phone = Phone(this, FakeInternet(host, other))
        phone.app.start()
        phone.settle()
        val first = phone.signInTo(host)
        phone.app.addInstallation()
        val second = phone.signInTo(other)
        phone.app.lock.change(LockDelay.AT_ONCE)
        phone.settle()
        assertEquals(second, phone.app.registry.value?.activeId)

        phone.app.remove(second)
        phone.settle()
        phone.leaveFor(1)
        assertTrue(phone.isLocked)
        phone.app.lock.unlock()
        phone.settle()

        phone.app.remove(first)
        phone.settle()
        assertNull(phone.app.lock.delay.value)
        phone.leaveFor(1)
        assertTrue(!phone.isLocked)
        phone.restart()
        assertTrue(!phone.isLocked)
    }

    @Test
    fun aRemovalThatEndsOffTheScreenLeavesNoLock() = runTest {
        val phone = Phone(this, FakeInternet(host))
        phone.app.start()
        phone.settle()
        val first = phone.signInTo(host)
        // A signed-out installation can be removed without an online revocation.
        phone.app.signOut()
        assertTrue(phone.settle() is AppState.SignIn)
        phone.app.lock.change(LockDelay.AT_ONCE)
        phone.settle()
        phone.app.leftScreen()
        phone.app.remove(first)
        phone.settle()
        phone.app.lock.returned()
        assertTrue(!phone.isLocked)
        assertEquals(AppState.Connect(), phone.settle())
    }
}
