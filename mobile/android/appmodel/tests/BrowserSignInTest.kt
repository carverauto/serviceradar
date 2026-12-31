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

    private fun TestScope.phoneAddingAnotherInstallation(): Phone {
        val phone = Phone(this, FakeInternet(host, other))
        phone.app.start()
        phone.settle()
        phone.signInTo(host)
        phone.app.addInstallation()
        phone.app.connect(other.host)
        assertTrue(phone.settle() is AppState.SignIn)
        return phone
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
    fun returningToTheSavedInstallationDiscardsTheBrowserAnswerAcrossRestart() = runTest {
        val phone = phoneAddingAnotherInstallation()
        val saved = checkNotNull(phone.app.registry.value?.activeId)
        val answer = other.approve(phone.askToSignIn())
        phone.app.browserClosed()
        phone.app.open(saved)
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)

        phone.restart()
        phone.app.start()
        phone.app.browserAnswered(answer)
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)
        assertTrue("/oauth/token" !in other.paths)
        assertNull(phone.storage.texts["pending"])
    }

    @Test
    fun enteringADifferentAddressDiscardsTheOldAnswerEvenWhenDiscoveryFails() = runTest {
        val phone = phoneAddingAnotherInstallation()
        val saved = checkNotNull(phone.app.registry.value?.activeId)
        val answer = other.approve(phone.askToSignIn())
        phone.app.browserClosed()
        phone.app.cancelAdding()
        phone.app.connect("host03.example.com")
        val failure = (phone.settle() as AppState.Connect).problem as ConnectProblem.CheckFailed
        assertEquals(Problem.OFFLINE, failure.failure.problem)

        phone.restart()
        phone.app.start()
        phone.app.browserAnswered(answer)
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)
        assertTrue("/oauth/token" !in other.paths)
        assertNull(phone.storage.texts["pending"])
    }

    @Test
    fun invalidInputAndRetryingTheSameAddressKeepTheBrowserAnswer() = runTest {
        val phone = phoneAddingAnotherInstallation()
        val provisional = checkNotNull(phone.state.installation).id
        val answer = other.approve(phone.askToSignIn())
        phone.app.browserClosed()
        phone.app.cancelAdding()
        phone.app.connect("https://")
        assertTrue((phone.settle() as AppState.Connect).problem is ConnectProblem.NotAnAddress)
        phone.app.connect("https://HOST02.example.com/")
        assertEquals(provisional, (phone.settle() as AppState.SignIn).installation.id)

        phone.restart()
        phone.app.start()
        phone.app.browserAnswered(answer)
        assertEquals(provisional, (phone.settle() as AppState.Ready).installation.id)
        assertEquals(1, other.sessions)
    }

    @Test
    fun reenteringTheSameAddressAfterRestartKeepsTheBrowserAnswer() = runTest {
        val phone = phone()
        val provisional = checkNotNull(phone.state.installation).id
        val answer = host.approve(phone.askToSignIn())

        phone.restart()
        phone.app.start()
        assertEquals(AppState.Connect(), phone.settle())
        phone.app.connect("https://")
        phone.app.browserAnswered(answer)
        assertTrue((phone.settle() as AppState.Connect).problem is ConnectProblem.NotAnAddress)
        assertTrue("/oauth/token" !in host.paths)
        phone.app.connect("https://HOST01.example.com/")
        assertEquals(provisional, (phone.settle() as AppState.SignIn).installation.id)

        phone.app.browserAnswered(answer)
        assertEquals(provisional, (phone.settle() as AppState.Ready).installation.id)
        assertEquals(1, host.sessions)
        assertNull(phone.storage.texts["pending"])
    }

    @Test
    fun restoringASavedInstallationKeepsThePendingSignInForAnotherAddress() = runTest {
        val phone = phoneAddingAnotherInstallation()
        val saved = checkNotNull(phone.app.registry.value?.activeId)
        val provisional = checkNotNull(phone.state.installation).id
        val page = phone.askToSignIn()

        phone.restart()
        phone.app.start()
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)

        phone.app.addInstallation()
        val answer = other.approve(page)
        phone.app.browserAnswered(answer)
        assertEquals(AppState.Connect(), phone.settle())
        assertTrue("/oauth/token" !in other.paths)
        phone.app.connect("https://HOST02.example.com/")
        assertEquals(provisional, (phone.settle() as AppState.SignIn).installation.id)
        phone.app.browserAnswered(answer)
        assertEquals(provisional, (phone.settle() as AppState.Ready).installation.id)
        assertEquals(1, other.sessions)
        assertNull(phone.storage.texts["pending"])
    }

    @Test
    fun retryingAFailedStartupRestoreKeepsThePendingSignInForAnotherAddress() = runTest {
        val phone = phoneAddingAnotherInstallation()
        val saved = checkNotNull(phone.app.registry.value?.activeId)
        val provisional = checkNotNull(phone.state.installation).id
        val page = phone.askToSignIn()

        phone.restart()
        host.isReachable = false
        phone.app.start()
        assertEquals(Problem.OFFLINE, (phone.settle() as AppState.Failed).failure.problem)

        phone.app.retry()
        assertEquals(Problem.OFFLINE, (phone.settle() as AppState.Failed).failure.problem)

        host.isReachable = true
        phone.app.retry()
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)

        phone.app.addInstallation()
        phone.app.connect("https://HOST02.example.com/")
        assertEquals(provisional, (phone.settle() as AppState.SignIn).installation.id)
        phone.app.browserAnswered(other.approve(page))
        assertEquals(provisional, (phone.settle() as AppState.Ready).installation.id)
        assertEquals(1, other.sessions)
        assertNull(phone.storage.texts["pending"])
    }

    @Test
    fun explicitlyOpeningSavedInstallationFromFailedStartupDiscardsPendingSignIn() = runTest {
        val phone = phoneAddingAnotherInstallation()
        val saved = checkNotNull(phone.app.registry.value?.activeId)
        val answer = other.approve(phone.askToSignIn())

        phone.restart()
        host.isReachable = false
        phone.app.start()
        assertEquals(Problem.OFFLINE, (phone.settle() as AppState.Failed).failure.problem)

        host.isReachable = true
        phone.storage.isReadOnly = true
        phone.app.open(saved)
        assertEquals(Problem.STORAGE_UNAVAILABLE, (phone.settle() as AppState.Failed).failure.problem)
        phone.app.browserAnswered(answer)
        assertEquals(Problem.STORAGE_UNAVAILABLE, (phone.settle() as AppState.Failed).failure.problem)

        phone.storage.isReadOnly = false
        phone.app.retry()
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)
        assertNull(phone.storage.texts["pending"])

        phone.restart()
        phone.app.start()
        phone.app.browserAnswered(answer)
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)
        assertTrue("/oauth/token" !in other.paths)
    }

    @Test
    fun explicitlyOpeningRestoredSavedInstallationDiscardsPendingSignIn() = runTest {
        val phone = phoneAddingAnotherInstallation()
        val saved = checkNotNull(phone.app.registry.value?.activeId)
        val answer = other.approve(phone.askToSignIn())

        phone.restart()
        phone.app.start()
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)

        phone.app.open(saved)
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)
        assertNull(phone.storage.texts["pending"])

        phone.app.browserAnswered(answer)
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)
        phone.restart()
        phone.app.start()
        phone.app.browserAnswered(answer)
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)
        assertTrue("/oauth/token" !in other.paths)
    }

    @Test
    fun retryingTheSwitchAlsoRetriesDeletingThePendingSignIn() = runTest {
        val phone = phoneAddingAnotherInstallation()
        val saved = checkNotNull(phone.app.registry.value?.activeId)
        phone.askToSignIn()
        phone.app.browserClosed()
        phone.storage.isReadOnly = true
        phone.app.open(saved)
        assertEquals(Problem.STORAGE_UNAVAILABLE, (phone.settle() as AppState.Failed).failure.problem)

        phone.storage.isReadOnly = false
        phone.app.retry()
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)
        assertNull(phone.storage.texts["pending"])
    }

    @Test
    fun aSavedInstallationCanResumeItsSignInWhenSelectedAgain() = runTest {
        val phone = Phone(this, FakeInternet(host, other))
        phone.app.start()
        phone.settle()
        val first = phone.signInTo(host)
        val second = phone.signInTo(other)
        phone.app.signOut()
        assertTrue(phone.settle() is AppState.SignIn)
        val answer = other.approve(phone.askToSignIn())
        phone.app.browserClosed()
        phone.app.open(first)
        assertEquals(first, (phone.settle() as AppState.Ready).installation.id)
        phone.app.open(second)
        assertTrue(phone.settle() is AppState.SignIn)
        phone.restart()
        phone.app.start()
        phone.app.browserAnswered(answer)
        assertEquals(second, (phone.settle() as AppState.Ready).installation.id)
    }

    @Test
    fun aProvisionalSignInSurvivesRestartWithAnotherInstallationSaved() = runTest {
        val phone = phoneAddingAnotherInstallation()
        val provisional = checkNotNull(phone.state.installation).id
        val answer = other.approve(phone.askToSignIn())
        phone.restart()
        phone.app.start()
        phone.app.browserAnswered(answer)
        assertEquals(provisional, (phone.settle() as AppState.Ready).installation.id)
        assertEquals(1, other.sessions)
    }

    @Test
    fun aBrowserAnswerCanFollowStartupWithNoSavedInstallation() = runTest { phone().answerAfterRestore(host) }

    @Test
    fun aBrowserAnswerCanFollowStartupRestore() = runTest { phoneAddingAnotherInstallation().answerAfterRestore(other) }

    @Test
    fun aBrowserAnswerCanArriveAfterRetryingTheStartupRestore() = runTest {
        phoneAddingAnotherInstallation().answerAfterRestore(other, offline = true)
    }

    private suspend fun Phone.answerAfterRestore(target: FakeInstallation, offline: Boolean = false) {
        val saved = app.registry.value?.activeId
        val provisional = checkNotNull(state.installation).id
        val page = askToSignIn()
        restart()
        if (offline) host.isReachable = false
        app.start()
        if (offline) {
            assertEquals(Problem.OFFLINE, (settle() as AppState.Failed).failure.problem)
            host.isReachable = true
            app.retry()
        }
        val restored = settle()
        assertEquals(saved, (restored as? AppState.Ready)?.installation?.id)
        if (saved == null) assertEquals(AppState.Connect(), restored)
        app.browserAnswered(callback("code=ignored&state=unknown"))
        assertEquals(restored, settle())
        assertTrue("/oauth/token" !in target.paths)
        app.browserAnswered(target.approve(page))
        assertEquals(provisional, (settle() as? AppState.Ready)?.installation?.id)
        assertEquals(provisional, app.registry.value?.activeId)
        assertEquals(1, target.sessions)
        assertNull(storage.texts["pending"])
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
