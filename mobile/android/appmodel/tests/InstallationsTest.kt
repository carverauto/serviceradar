package com.serviceradar.mobile.appmodel

import java.util.UUID
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Several saved installations, and how a session on one of them ends. */
@OptIn(ExperimentalCoroutinesApi::class)
class InstallationsTest {
    private val host = FakeInstallation("host01.example.com")
    private val other = FakeInstallation("host02.example.com")

    /** A phone signed in to [host] and then to [other]. */
    private fun TestScope.phone(): Phone {
        val phone = Phone(this, FakeInternet(host, other))
        phone.app.start()
        phone.settle()
        phone.signInTo(host)
        phone.signInTo(other)
        phone.storage.cached += phone.ids()
        return phone
    }

    private fun Phone.ids(): List<UUID> = checkNotNull(app.registry.value).installations.map { it.id }

    private val Phone.email: String?
        get() = (settle() as? AppState.Ready)?.account?.email

    private fun Phone.hasTokens(id: UUID) = "tokens/$id" in storage.texts

    @Test
    fun eachInstallationKeepsItsOwnSession() = runTest {
        val phone = phone()
        val (first, second) = phone.ids()
        phone.app.open(first)
        assertEquals("operator@host01.example.com", phone.email)
        phone.app.open(second)
        assertEquals("operator@host02.example.com", phone.email)
        assertEquals(emptyList<String>(), host.violations + other.violations)

        phone.app.open(first)
        phone.settle()
        phone.restart()
        phone.app.start()
        assertEquals("operator@host01.example.com", phone.email)
    }

    @Test
    fun aLateAnswerDoesNotChangeTheScreen() = runTest {
        val phone = phone()
        val (first, second) = phone.ids()
        phone.app.open(first)
        // The answer of the first installation is on its way.
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS * 3 / 2)
        phone.app.open(second)
        val seen = mutableListOf<AppState>()
        repeat(50) {
            advanceTimeBy(100)
            seen += phone.state
        }
        assertEquals(setOf(second), seen.map { it.installation?.id }.toSet())
        assertEquals("operator@host02.example.com", phone.email)
    }

    @Test
    fun aSavedAddressIsOpenedAndNotAddedAgain() = runTest {
        val phone = phone()
        val ids = phone.ids()
        phone.app.addInstallation()
        assertEquals(AppState.Connect(), phone.state)
        phone.app.connect("https://host01.example.com/dashboard")
        assertEquals("operator@host01.example.com", phone.email)
        assertEquals(ids, phone.ids())
    }

    @Test
    fun theUserCanChangeTheirMindAboutAdding() = runTest {
        val phone = phone()
        phone.app.addInstallation()
        phone.app.cancelAdding()
        assertEquals("operator@host02.example.com", phone.email)
    }

    @Test
    fun removingRevokesAndDeletes() = runTest {
        val phone = phone()
        val (first, second) = phone.ids()
        phone.app.remove(second)
        assertEquals(setOf(second), phone.app.removing.value)
        // The one used before takes its place.
        assertEquals("operator@host01.example.com", phone.email)
        assertEquals(0, other.sessions)
        assertEquals(listOf(first), phone.ids())
        assertEquals(setOf(first), phone.storage.cached)
        assertEquals(setOf("registry", "tokens/$first"), phone.storage.texts.keys)

        phone.app.remove(first)
        assertEquals(AppState.Connect(), phone.settle())
        assertEquals(setOf("registry"), phone.storage.texts.keys)
    }

    @Test
    fun anInstallationNotOpenedSinceTheStartIsRevokedToo() = runTest {
        val phone = phone()
        val (first, second) = phone.ids()
        phone.restart()
        phone.app.start()
        phone.settle()
        phone.app.remove(first)
        phone.settle()
        assertEquals(0, host.sessions)
        assertEquals(listOf(second), phone.ids())
        assertEquals("operator@host02.example.com", phone.email)
    }

    @Test
    fun removingWorksOffline() = runTest {
        val phone = phone()
        val (first, second) = phone.ids()
        phone.restart()
        host.isReachable = false
        other.isReachable = false
        phone.app.start()
        phone.settle()
        phone.app.remove(first)
        phone.app.remove(second)
        assertEquals(AppState.Connect(), phone.settle())
        assertEquals(setOf("registry"), phone.storage.texts.keys)
        assertEquals(emptySet<UUID>(), phone.storage.cached)
    }

    @Test
    fun allInstallationsCanBeRemovedAtOnce() = runTest {
        val phone = phone()
        val (first, second) = phone.ids()
        phone.app.remove(second)
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS)
        // Its removal ends later than that of the one on the screen.
        phone.app.remove(first)
        assertEquals(AppState.Connect(), phone.settle())
        assertEquals(emptyList<UUID>(), phone.ids())
    }

    @Test
    fun anInstallationThatCannotBeDeletedStaysListed() = runTest {
        val phone = phone()
        val (first, second) = phone.ids()
        phone.storage.isReadOnly = true
        phone.app.remove(first)
        phone.settle()
        assertEquals(first, phone.app.notRemoved.value?.id)
        assertEquals(listOf(first, second), phone.ids())
        assertEquals("operator@host02.example.com", phone.email)

        phone.storage.isReadOnly = false
        phone.app.remove(first)
        phone.settle()
        assertNull(phone.app.notRemoved.value)
        assertEquals(listOf(second), phone.ids())
        assertTrue(!phone.hasTokens(first))
    }

    @Test
    fun tokensThatCannotBeReadDoNotKeepAnInstallationOnThePhone() = runTest {
        val phone = phone()
        val (first, second) = phone.ids()
        phone.restart()
        phone.storage.isLocked = true
        phone.app.start()
        assertEquals(Problem.STORAGE_UNAVAILABLE, (phone.settle() as AppState.Failed).failure.problem)
        phone.app.remove(second)
        phone.settle()
        assertNull(phone.app.notRemoved.value)
        assertEquals(listOf(first), phone.ids())
        assertTrue(!phone.hasTokens(second))
        assertEquals(setOf(first), phone.storage.cached)
    }

    @Test
    fun signingOutDeletesTokensThatCannotBeRead() = runTest {
        val phone = phone()
        val (_, second) = phone.ids()
        phone.storage.isLocked = true
        phone.app.signOut()
        assertTrue(phone.settle() is AppState.SignIn)
        assertTrue(!phone.hasTokens(second))
        // The app still had them in memory.
        assertEquals(0, other.sessions)
    }

    @Test
    fun anAddressCanBeAddedAgainWhileItIsBeingRemoved() = runTest {
        val phone = phone()
        val (first, _) = phone.ids()
        phone.app.remove(first)
        phone.app.addInstallation()
        phone.app.connect(host.host)
        val added = (phone.settle() as AppState.SignIn).installation
        assertEquals("host01.example.com", added.displayName)
        assertTrue(added.id != first)
        assertEquals(added.id, phone.ids().last())
    }

    @Test
    fun signingOutLeavesNothingButTheAddress() = runTest {
        val phone = phone()
        val (first, second) = phone.ids()
        phone.app.signOut()
        // The user does not wait for it.
        phone.app.open(first)
        assertEquals("operator@host01.example.com", phone.email)
        assertEquals(0, other.sessions)
        assertTrue(!phone.hasTokens(second))
        assertEquals(setOf(first), phone.storage.cached)
        assertEquals(listOf(first, second), phone.ids())

        phone.app.signOut()
        assertEquals(null, (phone.settle() as AppState.SignIn).notice)
    }

    @Test
    fun aSignOutWhileAnEarlierOneIsUnderWayEndsTheNewSession() = runTest {
        val phone = phone()
        val (first, second) = phone.ids()
        phone.app.signOut()
        // The revocation of the first session is on its way.
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS / 2)
        phone.app.open(first)
        runCurrent()
        phone.app.open(second)
        runCurrent()
        phone.app.signIn()
        runCurrent()
        phone.app.browserAnswered(other.approve(phone.openBrowser()))
        assertTrue(phone.settle() is AppState.Ready)
        phone.storage.cached += second

        phone.app.signOut()
        assertEquals(null, (phone.settle() as AppState.SignIn).notice)
        assertEquals(0, other.sessions)
        assertTrue(!phone.hasTokens(second))
        assertEquals(setOf(first), phone.storage.cached)
    }

    @Test
    fun aSignOutThatCannotDeleteTheTokensIsNotReportedAsDone() = runTest {
        val phone = phone()
        val (_, second) = phone.ids()
        phone.storage.isReadOnly = true
        phone.app.signOut()
        assertEquals(Problem.STORAGE_UNAVAILABLE, (phone.settle() as AppState.Failed).failure.problem)
        phone.storage.isReadOnly = false
        phone.app.retry()
        assertTrue(phone.settle() is AppState.SignIn)
        assertTrue(!phone.hasTokens(second))
    }

    @Test
    fun aSessionThatTheServerEndedLeadsToSignInForThatInstallation() = runTest {
        val phone = phone()
        val (first, second) = phone.ids()
        other.endSessions()
        phone.app.refresh()
        val signIn = phone.settle() as AppState.SignIn
        assertEquals(second, signIn.installation.id)
        assertEquals(SignInNotice.SESSION_ENDED, signIn.notice)
        assertTrue(!phone.hasTokens(second))
        assertEquals(setOf(first), phone.storage.cached)
    }

    @Test
    fun aRefreshShowsNewPermissionsAndSurvivesABadNetwork() = runTest {
        val phone = phone()
        other.features = """{"id":"dashboards","available":false,"reason":"permission_required"}"""
        phone.app.refresh()
        assertTrue(phone.state is AppState.Ready)
        val ready = phone.settle() as AppState.Ready
        assertTrue(ready.bootstrap.features.none { it.available })

        other.isReachable = false
        phone.app.refresh()
        assertEquals(ready, phone.settle())

        // An administrator took the permission to use the app away.
        other.isReachable = true
        other.apiStatus = 403
        phone.app.refresh()
        assertEquals(Problem.NOT_ALLOWED, (phone.settle() as AppState.Failed).failure.problem)
        assertEquals(ready.installation, phone.state.installation)
    }
}
