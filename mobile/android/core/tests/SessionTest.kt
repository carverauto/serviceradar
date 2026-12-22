package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.FakeServer.Fault
import java.time.Clock
import java.time.Duration
import java.time.ZoneId
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SessionTest {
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
    fun aPostIsSentAgainAfterARefresh() = runTest {
        val bodies = mutableListOf<String>()
        val clock = VirtualClock(testScheduler)
        val server = FakeServer(clock)
        val store = MemoryTokenStore(server.signIn())
        val recording = HttpTransport { request ->
            if (request.url.endsWith("/api/query")) bodies += checkNotNull(request.body).decodeToString()
            server.send(request)
        }
        val session = session(recording, store, backgroundScope, clock)
        server.dropAccessTokens()

        session.post(checkNotNull(ServerPath.parse("/api/query")), buildJsonObject { put("query", "in:devices") })
        assertEquals(List(2) { """{"query":"in:devices"}""" }, bodies)
        assertEquals(1, server.refreshRequests)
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
        for (status in listOf(400, 401, 403, 404, 500, 503)) {
            phone.server.refreshErrorStatus = status
            val failure = phone.failure()
            assertFalse("$status", failure is ApiException.SessionEnded)
            // The code of a token error is no reason for the user to read.
            assertFalse("$status", failure is ApiException.Rejected)
            assertNotNull("$status", phone.store.tokens)
        }
        phone.server.refreshErrorStatus = null
        phone.request()
    }

    @Test
    fun noRefreshIsSentDuringThePauseTheServerAsksFor() = runTest {
        val phone = Phone(this)
        delay(EXPIRED)
        phone.server.faults += Fault.RATE_LIMITED
        assertEquals(7L, secondsToWait(phone))
        delay(2_500)
        assertEquals(5L, secondsToWait(phone))
        assertEquals(1, phone.server.refreshRequests)

        delay(4_500)
        phone.request()
        assertEquals(2, phone.server.refreshRequests)
        assertEquals(emptyList<String>(), phone.server.violations)
    }

    @Test
    fun aClockThatIsMovedBackDoesNotMakeThePauseLonger() = runTest {
        val real = VirtualClock(testScheduler)
        var offset = Duration.ZERO
        val clock =
            object : Clock() {
                override fun instant() = real.instant().plus(offset)

                override fun getZone() = real.zone

                override fun withZone(zone: ZoneId) = this
            }
        val server = FakeServer(real)
        val session = session(server, MemoryTokenStore(server.signIn()), backgroundScope, clock)
        delay(EXPIRED * 2)
        server.faults += Fault.RATE_LIMITED
        assertTrue(runCatching { session.get(Bootstrap.PATH) }.exceptionOrNull() is ApiException.ServerUnavailable)
        offset = Duration.ofMillis(-EXPIRED / 2)
        session.get(Bootstrap.PATH)
        assertEquals(2, server.refreshRequests)
    }

    @Test
    fun aValidTokenStillWorksDuringThePause() = runTest {
        val phone = Phone(this)
        delay(EARLY)
        phone.server.faults += Fault.RATE_LIMITED
        repeat(3) { phone.request() }
        assertEquals(1, phone.server.refreshRequests)
    }

    @Test
    fun aNewSessionDoesNotWaitForTheOldOne() = runTest {
        val phone = Phone(this)
        delay(EXPIRED)
        phone.server.faults += Fault.RATE_LIMITED
        assertEquals(7L, secondsToWait(phone))
        phone.signIn()
        phone.server.dropAccessTokens()
        phone.request()
        assertEquals(2, phone.server.refreshRequests)
    }

    private suspend fun secondsToWait(phone: Phone) =
        (phone.failure() as ApiException.ServerUnavailable).retryAfterSeconds

    private fun reply(status: Int) = HttpResponse(status, emptyMap(), ByteArray(0))

    private companion object {
        val EXPIRED = Phone.EXPIRED_MILLIS
        val EARLY = Phone.EARLY_MILLIS
    }
}
