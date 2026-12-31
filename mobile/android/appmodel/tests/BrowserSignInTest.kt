package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.SignInAttempt
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The trip through the browser. */
@OptIn(ExperimentalCoroutinesApi::class)
class BrowserSignInTest {
    private val host = FakeInstallation("host01.example.com")
    private val other = FakeInstallation("host02.example.com")

    /** A phone that waits on the sign-in screen of [host]. */
    private fun TestScope.phone(): Phone {
        val phone = Phone(this, FakeInternet(host, other))
        phone.app.start()
        phone.settle()
        phone.app.connect(host.host)
        phone.settle()
        return phone
    }

    private fun Phone.askToSignIn(): String {
        app.signIn()
        settle()
        return openBrowser()
    }

    private val Phone.notice: SignInNotice?
        get() = (settle() as? AppState.SignIn ?: throw AssertionError("$state")).notice

    private fun callback(query: String) = "${SignInAttempt.REDIRECT_URI}?$query"

    private fun stateOf(page: String) = page.substringAfter("&state=").substringBefore("&")

    @Test
    fun theUserSignsIn() = runTest {
        val phone = phone()
        val page = phone.askToSignIn()
        assertTrue(page.startsWith("https://host01.example.com/oauth/authorize?"))
        assertTrue("installation_id=${phone.state.installation?.id}" in page)
        assertNull("the page opens once", phone.app.browserPage.value)

        phone.app.browserAnswered(host.approve(page))
        // The activity is resumed right after it got the answer.
        phone.app.browserClosed()
        assertTrue(phone.settle() is AppState.Ready)
        assertEquals(1, host.sessions)
        assertNull(phone.storage.texts["pending"])
    }

    @Test
    fun theUserCanCancelAndStillFinishLater() = runTest {
        val phone = phone()
        val page = phone.askToSignIn()
        phone.app.browserClosed()
        assertNull(phone.notice)
        // The user only looked something up in this app.
        phone.app.browserAnswered(host.approve(page))
        assertTrue(phone.settle() is AppState.Ready)
    }

    @Test
    fun theUserCanRefuse() = runTest {
        val phone = phone()
        val state = stateOf(phone.askToSignIn())
        phone.app.browserAnswered(callback("error=access_denied&state=$state"))
        assertNull(phone.notice)
        assertNull(phone.storage.texts["pending"])

        val again = stateOf(phone.askToSignIn())
        phone.app.browserAnswered(callback("error=server_error&state=$again"))
        assertEquals(SignInNotice.NOT_ACCEPTED, phone.notice)
    }

    @Test
    fun theAttemptSurvivesTheEndOfTheProcess() = runTest {
        val phone = phone()
        val answer = host.approve(phone.askToSignIn())
        phone.restart()
        // The answer starts the app, so it arrives before the app has read its storage.
        phone.app.start()
        phone.app.browserAnswered(answer)
        assertTrue(phone.settle() is AppState.Ready)
        assertNull(phone.storage.texts["pending"])
    }

    @Test
    fun retryRediscoversAProvisionalInstallationAfterProcessRestart() = runTest {
        val phone = phone()
        val id = checkNotNull(phone.state.installation).id
        val answer = host.approve(phone.askToSignIn())
        phone.restart()
        host.isReachable = false
        phone.app.start()
        phone.app.browserAnswered(answer)
        assertEquals(Problem.OFFLINE, (phone.settle() as AppState.Failed).failure.problem)

        host.isReachable = true
        phone.app.retry()
        assertEquals(id, (phone.settle() as AppState.SignIn).installation.id)
        phone.app.browserAnswered(host.approve(phone.askToSignIn()))
        assertTrue(phone.settle() is AppState.Ready)
    }

    @Test
    fun retryRediscoversAProvisionalInstallationAfterColdStartRefusal() = runTest {
        val phone = phone()
        val id = checkNotNull(phone.state.installation).id
        val state = stateOf(phone.askToSignIn())
        phone.restart()
        phone.app.start()
        phone.app.browserAnswered(callback("error=access_denied&state=$state"))
        assertEquals(id, (phone.settle() as AppState.SignIn).installation.id)

        host.isReachable = false
        phone.app.signIn()
        assertEquals(Problem.OFFLINE, (phone.settle() as AppState.Failed).failure.problem)

        host.isReachable = true
        phone.app.retry()
        assertEquals(id, (phone.settle() as AppState.SignIn).installation.id)
        phone.app.browserAnswered(host.approve(phone.askToSignIn()))
        assertTrue(phone.settle() is AppState.Ready)
    }

    @Test
    fun anAnswerWorksOnlyOnce() = runTest {
        val phone = phone()
        val answer = host.approve(phone.askToSignIn())
        phone.app.browserAnswered(answer)
        phone.settle()
        phone.app.signOut()
        phone.settle()
        val before = host.paths.size
        phone.app.browserAnswered(answer)
        assertNull(phone.notice)
        phone.restart()
        phone.app.start()
        phone.app.browserAnswered(answer)
        assertNull(phone.notice)
        assertEquals(0, host.paths.drop(before).count { it == "/oauth/token" })
    }

    @Test
    fun anAnswerFromAnotherAppIsNotAccepted() = runTest {
        val phone = phone()
        val page = phone.askToSignIn()
        phone.app.browserAnswered(callback("code=code-1&state=made-up"))
        assertEquals(SignInNotice.NOT_ACCEPTED, phone.notice)
        assertEquals(0, host.paths.count { it == "/oauth/token" })
        // The real answer still counts.
        phone.app.browserAnswered(host.approve(page))
        assertTrue(phone.settle() is AppState.Ready)

        phone.app.browserAnswered(callback("code=code-1&state=made-up"))
        assertTrue(phone.settle() is AppState.Ready)
    }

    @Test
    fun aCodeTheServerRefusesLeadsBackToSignIn() = runTest {
        val phone = phone()
        val state = stateOf(phone.askToSignIn())
        phone.app.browserAnswered(callback("code=expired&state=$state"))
        assertEquals(SignInNotice.NOT_ACCEPTED, phone.notice)
    }

    @Test
    fun aPhoneWithoutABrowserSaysSo() = runTest {
        val phone = phone()
        phone.askToSignIn()
        phone.app.browserMissing()
        assertEquals(SignInNotice.NO_BROWSER, phone.notice)
    }

    @Test
    fun anAnswerForAnInstallationTheUserHasLeftIsIgnored() = runTest {
        val phone = phone()
        val answer = host.approve(phone.askToSignIn())
        phone.app.browserClosed()
        phone.app.connect(other.host)
        phone.settle()
        phone.app.browserAnswered(answer)
        assertEquals("host02.example.com", phone.settle().installation?.displayName)
        assertEquals(0, host.sessions)
    }

    @Test
    fun aSignInGoesOnWhileTheUserLooksAtAnotherInstallation() = runTest {
        val phone = phone()
        val id = checkNotNull(phone.state.installation).id
        phone.app.connect(other.host)
        val otherId = checkNotNull(phone.settle().installation).id
        phone.app.open(id)
        phone.settle()
        phone.app.browserAnswered(host.approve(phone.askToSignIn()))
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS / 2)
        phone.app.open(otherId)
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS)
        phone.app.open(id)
        assertTrue(phone.settle() is AppState.Ready)
        assertEquals(1, host.sessions)
    }

    @Test
    fun aSignInGoesOnWhileTheUserSwitchesBackAndForth() = runTest {
        val phone = phone()
        val id = checkNotNull(phone.state.installation).id
        phone.app.connect(other.host)
        val otherId = checkNotNull(phone.settle().installation).id
        phone.app.open(id)
        phone.settle()
        phone.app.browserAnswered(host.approve(phone.askToSignIn()))
        // The tokens are on their way until all visits are over.
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS / 2)
        repeat(2) {
            phone.app.open(otherId)
            advanceTimeBy(FakeInternet.ONE_WAY_MILLIS / 4)
            phone.app.open(id)
            advanceTimeBy(FakeInternet.ONE_WAY_MILLIS / 4)
        }
        assertTrue(phone.settle() is AppState.Ready)
        assertEquals(1, host.sessions)
    }

    @Test
    fun tokensThatCannotBeStoredAreNotLost() = runTest {
        val phone = phone()
        val answer = host.approve(phone.askToSignIn())
        val storage = phone.storage
        phone.app.browserAnswered(answer)
        // The attempt is used up, and the code is on its way.
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS)
        storage.isReadOnly = true
        assertEquals(Problem.STORAGE_UNAVAILABLE, (phone.settle() as AppState.Failed).failure.problem)
        storage.isReadOnly = false
        phone.app.retry()
        assertTrue(phone.settle() is AppState.Ready)
        assertEquals(1, host.sessions)
    }
}
