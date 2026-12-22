package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.FakeServer.Fault
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** How a session changes hands. */
class SignInAndOutTest {
    @Test
    fun signInExchangesTheCodeAndKeepsTheTokens() = runTest {
        val forms = mutableListOf<Map<String, String>>()
        val transport = HttpTransport { request ->
            forms += FakeServer.form(request) + ("path" to request.url)
            val body =
                """{"access_token":"access-1","token_type":"Bearer","expires_in":3600,"refresh_token":"refresh-1"}"""
            HttpResponse(200, emptyMap(), body.toByteArray())
        }
        val store = MemoryTokenStore()
        val session = session(transport, store, backgroundScope, VirtualClock(testScheduler))
        assertFalse(session.isSignedIn())

        val verifier = "verifier-1".padEnd(43, 'x')
        val attempt = SignInAttempt(state = "state-1", codeVerifier = verifier)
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
                "code_verifier" to verifier,
            )
        assertEquals(listOf(expected), forms)
    }

    @Test
    fun aCallerThatLeavesDoesNotStopTheSignIn() = runTest {
        val phone = Phone(this, signedIn = false)
        val screen = launch { phone.signIn() }
        delay(ANSWER_ON_THE_WAY)
        screen.cancelAndJoin()
        delay(FakeServer.ONE_WAY_MILLIS)
        phone.request()
    }

    @Test
    fun signOutAlsoStopsASignInThatIsUnderWay() = runTest {
        val phone = Phone(this, signedIn = false)
        val signIn = async { runCatching { phone.signIn() }.exceptionOrNull() }
        delay(ANSWER_ON_THE_WAY)
        phone.session.signOut()
        assertTrue(signIn.await() is ApiException.SessionEnded)
        assertFalse(phone.session.isSignedIn())
        assertNull(phone.store.tokens)
        assertFalse(phone.server.hasLiveGrant)
    }

    @Test
    fun theEndOfTheOldSessionDoesNotStopASignIn() = runTest {
        val phone = Phone(this)
        delay(Phone.EXPIRED_MILLIS)
        val attempt = SignInAttempt.start()
        val callback = phone.server.approve(attempt.state)
        val request = async { phone.failure() }
        delay(ANSWER_ON_THE_WAY)
        val signIn = async { phone.session.signIn(attempt, callback) }
        assertTrue(request.await() is ApiException.SessionEnded)
        signIn.await()
        phone.request()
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
        delay(Phone.EXPIRED_MILLIS)
        val request = async { phone.failure() }
        delay(ANSWER_ON_THE_WAY)
        // The server does not hear of the sign-out, so it still accepts the new tokens.
        phone.server.faults += Fault.REQUEST_LOST
        phone.session.signOut()
        assertTrue(request.await() is ApiException.SessionEnded)
        assertNull(phone.store.tokens)
        assertFalse(phone.session.isSignedIn())
    }

    @Test
    fun aRequestOfTheOldSessionNeverGoesOnWithTheNewOne() = runTest {
        val sent = mutableListOf<String>()
        val clock = VirtualClock(testScheduler)
        val server = FakeServer(clock)
        val store = MemoryTokenStore(server.signIn())
        val recording = HttpTransport { request ->
            request.headers["Authorization"]?.let { sent += it }
            server.send(request)
        }
        val session = session(recording, store, backgroundScope, clock)
        val old = "Bearer ${store.tokens?.accessToken}"
        val attempt = SignInAttempt.start()
        val callback = server.approve(attempt.state)
        val signIn = async { session.signIn(attempt, callback) }
        // The new tokens are there before the old one is refused.
        delay(FakeServer.ONE_WAY_MILLIS)
        val request = async { runCatching { session.get(Bootstrap.PATH) }.exceptionOrNull() }
        signIn.await()
        assertTrue(request.await() is ApiException.SessionEnded)
        assertEquals(listOf(old), sent)
        session.get(Bootstrap.PATH)
    }

    @Test
    fun aRequestThatWaitsForARefreshEndsWhenTheUserSignsInAgain() = runTest {
        val phone = Phone(this)
        delay(Phone.EXPIRED_MILLIS)
        val attempt = SignInAttempt.start()
        val callback = phone.server.approve(attempt.state)
        val signIn = async { phone.session.signIn(attempt, callback) }
        delay(FakeServer.ONE_WAY_MILLIS)
        val request = async { phone.failure() }
        signIn.await()
        assertTrue(request.await() is ApiException.SessionEnded)
        phone.request()
    }

    private companion object {
        /** The server has handled a request, and its answer is on the way. */
        const val ANSWER_ON_THE_WAY = FakeServer.ONE_WAY_MILLIS + 1
    }
}
