package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.IncompatibleInstallationException.Problem
import java.io.IOException
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ApiClientTest {
    private val sent = mutableListOf<HttpRequest>()

    private fun client(answer: () -> HttpResponse) =
        ApiClient(INSTALLATION) { request ->
            sent += request
            answer()
        }

    private fun reply(status: Int, headers: Map<String, String> = emptyMap(), body: String = "") =
        HttpResponse(status, headers, body.toByteArray())

    private suspend fun getFailure(answer: () -> HttpResponse): Throwable? =
        runCatching { client(answer).get(Bootstrap.PATH, "access-1") }.exceptionOrNull()

    @Test
    fun sendsTheTokenToTheInstallation() = runTest {
        val body = client { reply(200, body = "{}") }.get(Bootstrap.PATH, "access-1")
        assertArrayEquals("{}".toByteArray(), body)
        assertEquals("https://host01.example.com/api/mobile/v1/bootstrap", sent.single().url)
        assertEquals("Bearer access-1", sent.single().headers["Authorization"])
    }

    @Test
    fun aRedirectIsAnErrorAndGetsNoSecondRequest() = runTest {
        val failure = getFailure { reply(302, mapOf("Location" to "https://other.example.net/")) }
        assertEquals(302, (failure as ApiException.Unexpected).status)
        assertEquals(1, sent.size)
    }

    @Test
    fun failuresAreTyped() = runTest {
        assertTrue(getFailure { throw IOException("no route") } is ApiException.Offline)
        assertTrue(getFailure { throw ResponseTooLargeException() } is ApiException.Unexpected)
        assertTrue(getFailure { reply(403) } is ApiException.Forbidden)
        assertTrue(getFailure { reply(404) } is ApiException.NotFound)
        assertEquals(418, (getFailure { reply(418) } as ApiException.Unexpected).status)

        val waits =
            mapOf("120" to 120L, "-1" to null, "Fri, 01 Jan 2027 00:00:00 GMT" to null).mapValues { (value, _) ->
                (getFailure { reply(503, mapOf("retry-after" to value)) } as ApiException.ServerUnavailable)
                    .retryAfterSeconds
            }
        assertEquals(mapOf("120" to 120L, "-1" to null, "Fri, 01 Jan 2027 00:00:00 GMT" to null), waits)
    }

    @Test
    fun aBodyOverTheLimitIsRefused() = runTest {
        // This transport ignores the limit it was given.
        val failure = getFailure { HttpResponse(200, emptyMap(), ByteArray(sent.last().maxResponseBytes + 1)) }
        assertTrue(failure is ApiException.Unexpected)
    }

    @Test
    fun discoveryNeedsADocument() = runTest {
        assertEquals("serviceradar-mobile", client { reply(200, body = DISCOVERY_JSON) }.discover().oauth.clientId)

        val others = listOf(reply(200, body = "<html></html>"), reply(404), reply(301, body = DISCOVERY_JSON))
        for (other in others) {
            val failure = runCatching { client { other }.discover() }.exceptionOrNull()
            assertEquals(Problem.NOT_SERVICERADAR, (failure as IncompatibleInstallationException).problem)
        }

        // A server that is down may still be ServiceRadar.
        val down = runCatching { client { reply(503) }.discover() }.exceptionOrNull()
        assertTrue(down is ApiException.ServerUnavailable)
    }
}
