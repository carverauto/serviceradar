package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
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
    private fun TestScope.phone(internet: HttpTransport = FakeInternet(host, other)): Phone {
        val phone = Phone(this, internet)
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
    fun cancellingANewSignInPreservesTheOtherInstallationsTiles() = runTest {
        val phone = Phone(this, FakeInternet(host, other))
        phone.app.start()
        phone.settle()
        val first = phone.signInTo(host)
        var cleared = false
        phone.whileTilesAreDeleted = { cleared = true }
        phone.app.addInstallation()
        phone.app.connect(other.host)
        assertTrue(phone.settle() is AppState.SignIn)
        phone.app.signIn()
        phone.settle()
        phone.openBrowser()
        phone.app.browserClosed()
        assertTrue(phone.settle() is AppState.SignIn)

        assertEquals(first, phone.app.registry.value?.activeId)
        assertTrue(!cleared)
    }

    @Test
    fun aBackgroundPublicationUpdatesLastUsedForReplacementOrder() = runTest {
        val third = FakeInstallation("host03.example.com")
        val phone = Phone(this, FakeInternet(host, other, third))
        phone.app.start()
        phone.settle()
        val first = phone.signInTo(host)

        advanceTimeBy(10_000)
        phone.app.addInstallation()
        phone.app.connect(other.host)
        val provisional = (phone.settle() as AppState.SignIn).installation.id
        phone.app.cancelAdding()

        advanceTimeBy(10_000)
        phone.signInTo(third)

        advanceTimeBy(10_000)
        phone.app.addInstallation()
        phone.app.connect(other.host)
        assertTrue(phone.settle() is AppState.SignIn)
        phone.app.signIn()
        phone.settle()
        val answer = other.approve(phone.openBrowser())
        phone.app.browserAnswered(answer)
        advanceTimeBy(FakeInternet.ONE_WAY_MILLIS / 2)
        phone.app.open(first)
        assertEquals("operator@host01.example.com", phone.email)
        assertTrue(phone.ids().contains(provisional))

        phone.app.remove(first)
        assertEquals("operator@host02.example.com", phone.email)
        assertEquals(provisional, phone.state.installation?.id)
    }

    @Test
    fun reselectingTheDisplayedInstallationKeepsTheDashboardOffline() = runTest {
        val phone = phone()
        val ready = phone.state as AppState.Ready
        ready.screens.openSearch(Tab.DASHBOARDS)
        val path = ready.screens.paths.value.getValue(Tab.DASHBOARDS)
        other.isReachable = false

        phone.app.chooseFromList(ready.installation.id)
        assertEquals(ready, phone.settle())
        assertEquals(path, (phone.state as AppState.Ready).screens.paths.value.getValue(Tab.DASHBOARDS))

        phone.app.chooseFromList(phone.ids().first())
        assertEquals("operator@host01.example.com", phone.email)
    }

    private fun reselectWithPendingSignIn(select: suspend Phone.(UUID, String) -> Unit) = runTest {
        val phone = Phone(this, FakeInternet(host, other))
        phone.app.start()
        phone.settle()
        val saved = phone.signInTo(host)
        phone.app.addInstallation()
        phone.app.connect(other.host)
        assertTrue(phone.settle() is AppState.SignIn)
        phone.app.signIn()
        phone.settle()
        val answer = other.approve(phone.openBrowser())

        phone.restart()
        phone.select(saved, answer)
        assertNull(phone.storage.texts["pending"])
        phone.restart()
        phone.app.start()
        phone.app.browserAnswered(answer)
        assertEquals(saved, (phone.settle() as AppState.Ready).installation.id)
        assertTrue("/oauth/token" !in other.paths)
    }

    @Test
    fun reselectingAfterFailedStartupDiscardsPendingSignIn() = reselectWithPendingSignIn { saved, answer ->
        host.isReachable = false
        app.start()
        assertEquals(Problem.OFFLINE, (settle() as AppState.Failed).failure.problem)

        host.isReachable = true
        storage.isReadOnly = true
        app.chooseFromList(saved)
        assertEquals(Problem.STORAGE_UNAVAILABLE, (settle() as AppState.Failed).failure.problem)
        app.browserAnswered(answer)
        assertEquals(Problem.STORAGE_UNAVAILABLE, (settle() as AppState.Failed).failure.problem)

        storage.isReadOnly = false
        app.retry()
        assertEquals(saved, (settle() as AppState.Ready).installation.id)
    }

    @Test
    fun selectingAfterFailedCallbackDeletionDiscardsPendingSignIn() = reselectWithPendingSignIn { saved, answer ->
        app.start()
        assertEquals(saved, (settle() as AppState.Ready).installation.id)

        storage.isReadOnly = true
        app.browserAnswered(answer)
        assertEquals(Problem.STORAGE_UNAVAILABLE, (settle() as AppState.Failed).failure.problem)

        storage.isReadOnly = false
        app.chooseFromList(saved)
        assertEquals(saved, (settle() as AppState.Ready).installation.id)
    }

    @Test
    fun reselectingAfterStartupDiscardsPendingSignIn() = reselectWithPendingSignIn { saved, answer ->
        app.start()
        assertEquals(saved, (settle() as AppState.Ready).installation.id)
        app.chooseFromList(saved)
        assertEquals(saved, (settle() as AppState.Ready).installation.id)
        assertNull(storage.texts["pending"])
        app.browserAnswered(answer)
        assertEquals(saved, (settle() as AppState.Ready).installation.id)
    }

    @Test
    fun reselectingWhileLoadingDiscardsPendingSignIn() = reselectWithPendingSignIn { saved, answer ->
        app.start()
        val loading = app.state.first { it is AppState.Loading }
        assertEquals(saved, loading.installation?.id)
        app.chooseFromList(saved)
        assertEquals(loading, state)
        app.browserAnswered(answer)
        assertEquals(loading, state)
        assertEquals(saved, (settle() as AppState.Ready).installation.id)
    }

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
        assertTrue(added.id !in phone.ids())
        assertEquals(added.id, phone.signInTo(host))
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

    /** Holds the next revocation until the test releases it. */
    private class HeldRevocation(private val internet: HttpTransport) : HttpTransport {
        var isHolding = false
        val sent = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()

        override suspend fun send(request: HttpRequest): HttpResponse {
            if (isHolding && request.url.endsWith("/oauth/revoke")) {
                isHolding = false
                sent.complete(Unit)
                release.await()
            }
            return internet.send(request)
        }
    }

    @Test
    fun aSignOutWhileAnEarlierOneIsUnderWayEndsTheNewSession() = runTest {
        val internet = HeldRevocation(FakeInternet(host, other))
        val phone = phone(internet)
        val (first, second) = phone.ids()
        internet.isHolding = true
        phone.app.signOut()
        internet.sent.await()
        phone.app.open(first)
        phone.settle()
        phone.app.open(second)
        assertTrue(phone.settle() is AppState.SignIn)
        phone.app.signIn()
        phone.settle()
        phone.app.browserAnswered(other.approve(phone.openBrowser()))
        assertTrue(phone.settle() is AppState.Ready)
        phone.storage.cached += second

        phone.app.signOut()
        assertEquals(null, (phone.settle() as AppState.SignIn).notice)
        // Only the session of the first sign-in is left, as its revocation is still held.
        assertEquals(1, other.sessions)
        internet.release.complete(Unit)
        assertEquals(null, (phone.settle() as AppState.SignIn).notice)
        assertEquals(0, other.sessions)
        assertTrue(!phone.hasTokens(second))
        assertEquals(setOf(first), phone.storage.cached)
        assertTrue(phone.hasTokens(first))
        assertEquals(1, host.sessions)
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
    fun aLateEndOfTheSessionKeepsTheTokensOfANewSignIn() = runTest {
        val phone = phone()
        val (_, second) = phone.ids()
        val tiles = CompletableDeferred<Unit>()
        phone.whileTilesAreDeleted = { withContext(NonCancellable) { tiles.await() } }
        other.endSessions()
        phone.app.refresh()
        phone.settle()
        phone.whileTilesAreDeleted = {}
        phone.app.signOut()
        assertTrue(phone.settle() is AppState.SignIn)
        phone.app.signIn()
        phone.settle()
        phone.app.browserAnswered(other.approve(phone.openBrowser()))
        assertTrue(phone.settle() is AppState.Ready)

        tiles.complete(Unit)
        assertTrue(phone.settle() is AppState.Ready)
        assertTrue(phone.hasTokens(second))
    }

    @Test
    fun aRefreshShowsNewPermissionsAndSurvivesABadNetwork() = runTest {
        val phone = phone()
        other.features = """{"id":"dashboards","available":false,"reason":"permission_required"}"""
        phone.app.refresh()
        assertTrue(phone.state is AppState.Ready)
        val ready = phone.settle() as AppState.Ready
        assertTrue(Tab.DASHBOARDS !in ready.areas.tabs)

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
