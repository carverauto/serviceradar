package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.FakeServer.Fault
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SessionTest {
    private class Phone(scope: TestScope) {
        val clock = VirtualClock(scope.testScheduler)
        val server = FakeServer(clock)
        val store = MemoryTokenStore(server.signIn())
        val session = session(server, store, scope.backgroundScope, clock)

        suspend fun request() = session.get(Bootstrap.PATH)

        suspend fun failure(): Throwable? = runCatching { request() }.exceptionOrNull()
    }

    @Test
    fun manyCallersShareOneRefresh() = runTest {
        val phone = Phone(this)
        phone.server.dropAccessTokens()
        List(20) { async { phone.request() } }.awaitAll()
        assertEquals(1, phone.server.refreshRequests)
    }

    @Test
    fun manyCallersShareOneFailedRefresh() = runTest {
        val phone = Phone(this)
        delay(EXPIRED)
        phone.server.faults += Fault.REQUEST_LOST
        val failures = List(20) { async { phone.failure() } }.awaitAll()
        assertTrue(failures.all { it is ApiException.Offline })
        assertEquals(1, phone.server.refreshRequests)
    }

    @Test
    fun aCallerThatLeavesDoesNotStopTheRefresh() = runTest {
        val phone = Phone(this)
        delay(EXPIRED)
        val first = launch { phone.request() }
        delay(FakeServer.ONE_WAY_MILLIS / 2)
        val second = async { phone.request() }
        delay(1)
        first.cancelAndJoin()
        second.await()
        assertEquals(1, phone.server.refreshRequests)
    }

    @Test
    fun refreshesShortlyBeforeExpiry() = runTest {
        val phone = Phone(this)
        delay(EARLY - 5_000)
        phone.request()
        assertEquals(0, phone.server.refreshRequests)
        delay(5_000)
        phone.request()
        assertEquals(1, phone.server.refreshRequests)
    }

    @Test
    fun anEarlyRefreshThatFailsDoesNotFailTheRequest() = runTest {
        val phone = Phone(this)
        delay(EARLY)
        phone.server.faults += Fault.UNAVAILABLE
        phone.request()
        assertEquals(1, phone.server.refreshRequests)
    }

    @Test
    fun aSecond401IsReportedAndKeepsTheSession() = runTest {
        val paths = mutableListOf<String>()
        val clock = VirtualClock(testScheduler)
        val server = FakeServer(clock)
        val store = MemoryTokenStore(server.signIn())
        val refusing = HttpTransport { request ->
            paths += request.url.removePrefix(FakeServer.ORIGIN)
            if (request.method == HttpRequest.Method.POST) server.send(request) else reply(401)
        }
        val session = session(refusing, store, backgroundScope, clock)

        val failure = runCatching { session.get(Bootstrap.PATH) }.exceptionOrNull()
        assertEquals(401, (failure as ApiException.Unexpected).status)
        assertEquals(listOf(Bootstrap.PATH.value, "/oauth/token", Bootstrap.PATH.value), paths)
        assertTrue(session.isSignedIn())
    }

    @Test
    fun aRevokedDeviceMustSignInAgain() = runTest {
        val phone = Phone(this)
        phone.server.revokeDevice()
        assertTrue(phone.failure() is ApiException.SessionEnded)
        assertNull(phone.store.tokens)

        // The next request does not ask the server again.
        assertTrue(phone.failure() is ApiException.SessionEnded)
        assertEquals(1, phone.server.refreshRequests)
    }

    @Test
    fun otherRefreshFailuresKeepTheTokens() = runTest {
        val phone = Phone(this)
        delay(EXPIRED)
        phone.server.faults += Fault.RATE_LIMITED
        assertEquals(7L, (phone.failure() as ApiException.ServerUnavailable).retryAfterSeconds)
        for (status in listOf(400, 401, 403, 404, 500, 503)) {
            phone.server.refreshErrorStatus = status
            assertFalse("$status", phone.failure() is ApiException.SessionEnded)
            assertNotNull("$status", phone.store.tokens)
        }
        phone.server.refreshErrorStatus = null
        phone.request()
    }

    @Test
    fun tokensThatCannotBeStoredAreNotUsed() = runTest {
        val phone = Phone(this)
        phone.server.isStored = phone.store::hasSeen
        delay(EXPIRED)
        phone.store.failing = true
        assertTrue(phone.failure() is ApiException.Unexpected)
        phone.store.failing = false
        phone.request()
        assertEquals(emptyList<String>(), phone.server.violations)
    }

    @Test
    fun signOutRevokesTheSession() = runTest {
        val phone = Phone(this)
        val refreshToken = phone.store.tokens?.refreshToken
        phone.session.signOut()
        assertEquals(refreshToken, phone.server.revokedToken)
        assertNull(phone.store.tokens)
        assertTrue(phone.failure() is ApiException.SessionEnded)
    }

    @Test
    fun signOutClearsTheTokensOffline() = runTest {
        val phone = Phone(this)
        phone.server.faults += Fault.REQUEST_LOST
        phone.session.signOut()
        assertNull(phone.server.revokedToken)
        assertNull(phone.store.tokens)
    }

    @Test
    fun aRefreshThatEndsAfterSignOutBringsNothingBack() = runTest {
        val phone = Phone(this)
        delay(EXPIRED)
        val request = async { phone.failure() }
        delay(FakeServer.ONE_WAY_MILLIS + 1)
        // The server does not hear of the sign-out, so it still accepts the new tokens.
        phone.server.faults += Fault.REQUEST_LOST
        phone.session.signOut()
        assertTrue(request.await() is ApiException.SessionEnded)
        assertNull(phone.store.tokens)
        assertFalse(phone.session.isSignedIn())
    }

    @Test
    fun signInExchangesTheCodeAndKeepsTheTokens() = runTest {
        val forms = mutableListOf<Map<String, String>>()
        val transport = HttpTransport { request ->
            forms += FakeServer.form(request) + ("path" to request.url)
            reply(
                200,
                """{"access_token":"access-1","token_type":"Bearer","expires_in":3600,"refresh_token":"refresh-1"}""",
            )
        }
        val store = MemoryTokenStore()
        val session = session(transport, store, backgroundScope, VirtualClock(testScheduler))
        assertFalse(session.isSignedIn())

        val attempt = SignInAttempt(state = "state-1", codeVerifier = "verifier-1")
        session.signIn(attempt, "${SignInAttempt.REDIRECT_URI}?code=a%2Bb%26c&state=state-1")
        assertTrue(session.isSignedIn())
        assertEquals("refresh-1", store.tokens?.refreshToken)
        val expected =
            mapOf(
                "path" to "https://host01.example.com/oauth/token",
                "grant_type" to "authorization_code",
                "code" to "a+b&c",
                "redirect_uri" to "com.serviceradar.mobile:/oauth/callback",
                "client_id" to "serviceradar-mobile",
                "code_verifier" to "verifier-1",
            )
        assertEquals(listOf(expected), forms)
    }

    private fun reply(status: Int, body: String = "") = HttpResponse(status, emptyMap(), body.toByteArray())

    private companion object {
        val EXPIRED = FakeServer.ACCESS_LIFETIME.toMillis()
        val EARLY = EXPIRED - 60_000
    }
}
