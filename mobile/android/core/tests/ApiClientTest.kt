package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.IncompatibleInstallationException.Problem
import java.io.IOException
import java.security.cert.CertificateException
import javax.net.ssl.SSLException
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLPeerUnverifiedException
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ApiClientTest {
    private val sent = mutableListOf<HttpRequest>()

    private fun client(answer: () -> HttpResponse) = ApiClient(INSTALLATION) { request ->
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
    fun aQueryKeepsItsText() = runTest {
        client { reply(200) }.get(Bootstrap.PATH, "access-1", mapOf("q" to "B12 & é+1", "page" to "2"))
        val url = "https://host01.example.com/api/mobile/v1/bootstrap?q=B12+%26+%C3%A9%2B1&page=2"
        assertEquals(url, sent.single().url)
    }

    @Test
    fun aQueryNameKeepsItsText() = runTest {
        client { reply(200) }.get(Bootstrap.PATH, "access-1", mapOf("filter[site] & name" to "1"))
        val url = "https://host01.example.com/api/mobile/v1/bootstrap?filter%5Bsite%5D+%26+name=1"
        assertEquals(url, sent.single().url)
    }

    @Test
    fun postsJsonWithTheToken() = runTest {
        val body = buildJsonObject { put("query", "in:logs \"é\"") }
        client { reply(200) }.postJson(Bootstrap.PATH, "access-1", body)
        assertEquals(HttpRequest.Method.POST, sent.single().method)
        assertEquals("application/json", sent.single().headers["Content-Type"])
        assertEquals("Bearer access-1", sent.single().headers["Authorization"])
        assertEquals("""{"query":"in:logs \"é\""}""", checkNotNull(sent.single().body).decodeToString())
    }

    @Test
    fun aCallerCanReadARefusalItselfButNotAnExpiredToken() = runTest {
        val call = ApiCall(HttpRequest.Method.DELETE, Bootstrap.PATH, maxResponseBytes = MEBIBYTE)
        val refusal = client { reply(409, body = "{}") }.answer(call, "access-1")
        assertEquals(409, refusal.status)
        assertArrayEquals("{}".toByteArray(), refusal.body)
        assertEquals(HttpRequest.Method.DELETE, sent.single().method)

        // The session has to refresh it.
        val expired = runCatching { client { reply(401) }.answer(call, "access-1") }.exceptionOrNull()
        assertEquals(401, (expired as ApiException.Unexpected).status)
    }

    @Test
    fun aRejectionCarriesTheReason() = runTest {
        val reasons =
            listOf("""{"error":"unknown field"}""", """{"error":7}""", "<html>").map { body ->
                (getFailure { reply(400, body = body) } as ApiException.Rejected).reason
            }
        assertEquals(listOf("unknown field", null, null), reasons)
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
            listOf("120", "-1", "Fri, 01 Jan 2027 00:00:00 GMT", "${Long.MAX_VALUE}").map { value ->
                (getFailure { reply(503, mapOf("retry-after" to value)) } as ApiException.ServerUnavailable)
                    .retryAfterSeconds
            }
        assertEquals(listOf(120L, null, null, 3600L), waits)
    }

    @Test
    fun aRefusedCertificateIsNotOffline() = runTest {
        val untrusted = SSLHandshakeException("no trust anchor").apply { initCause(CertificateException()) }
        assertTrue(getFailure { throw untrusted } is ApiException.UntrustedCertificate)
        assertTrue(getFailure { throw SSLPeerUnverifiedException("other host") } is ApiException.UntrustedCertificate)
        // Android reports a connection that breaks under TLS this way.
        assertTrue(getFailure { throw SSLException("connection reset") } is ApiException.Offline)
    }

    @Test
    fun aBodyOverTheLimitIsRefused() = runTest {
        // This transport ignores the limit it was given.
        val failure = getFailure { HttpResponse(200, emptyMap(), ByteArray(sent.last().maxResponseBytes + 1)) }
        assertTrue(failure is ApiException.Unexpected)
        assertEquals(8 * MEBIBYTE, sent.last().maxResponseBytes)

        val page = client { HttpResponse(200, emptyMap(), ByteArray(MEBIBYTE + 1)) }
        assertTrue(runCatching { page.discover() }.exceptionOrNull() is ApiException.Unexpected)
        assertEquals(MEBIBYTE, sent.last().maxResponseBytes)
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

    private companion object {
        const val MEBIBYTE = 1024 * 1024
    }
}
