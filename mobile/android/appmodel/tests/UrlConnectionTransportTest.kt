package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.ApiClient
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpRequest.Method
import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.core.ResponseTooLargeException
import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpsConfigurator
import com.sun.net.httpserver.HttpsServer
import java.io.File
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.security.KeyStore
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.net.ssl.HttpsURLConnection
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManagerFactory
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.BeforeClass
import org.junit.Test

/** Against a real HTTPS server on this machine, with a certificate that only this test trusts. */
class UrlConnectionTransportTest {
    private val server = HttpsServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0)
    private val threads = Executors.newCachedThreadPool()
    private val requests = mutableListOf<String>()
    private val transport = UrlConnectionTransport(Dispatchers.IO)
    private val origin get() = "https://localhost:${server.address.port}"

    @Before
    fun startServer() {
        HttpsURLConnection.setDefaultSSLSocketFactory(trusting.socketFactory)
        server.httpsConfigurator = HttpsConfigurator(serving)
        server.executor = threads
        server.start()
    }

    @After
    fun stopServer() {
        server.stop(0)
        threads.shutdownNow()
    }

    private fun on(path: String, answer: HttpExchange.() -> Unit) {
        server.createContext(path) { exchange ->
            requests += "${exchange.requestMethod} ${exchange.requestURI}"
            try {
                exchange.answer()
            } finally {
                exchange.close()
            }
        }
    }

    private fun HttpExchange.reply(status: Int, text: String) {
        val body = text.toByteArray()
        sendResponseHeaders(status, body.size.toLong())
        responseBody.write(body)
    }

    private fun get(path: String, limit: Int = 100) =
        HttpRequest(Method.GET, "$origin$path", mapOf("Authorization" to "Bearer access-1"), null, limit)

    private suspend fun failure(request: HttpRequest, transport: UrlConnectionTransport = this.transport) =
        runCatching { transport.send(request) }.exceptionOrNull()

    @Test
    fun sendsHeadersAndBodyAndReturnsTheAnswer() = runBlocking {
        val seen = mutableListOf<String?>()
        on("/form") {
            seen += requestHeaders.getFirst("Content-Type")
            seen += requestBody.readBytes().decodeToString()
            responseHeaders.add("Retry-After", "7")
            reply(503, "busy")
        }
        val body = "code=a%2Bb".toByteArray()
        val response =
            transport.send(HttpRequest(Method.POST, "$origin/form", mapOf("Content-Type" to "text/x-form"), body, 100))
        assertEquals(listOf("text/x-form", "code=a%2Bb"), seen)
        assertEquals(503, response.status)
        assertEquals("7", response.header("retry-after"))
        assertArrayEquals("busy".toByteArray(), response.body)
    }

    @Test
    fun aRedirectIsReturnedAndNotFollowed() = runBlocking {
        on("/moved") {
            responseHeaders.add("Location", "$origin/target")
            reply(302, "")
        }
        on("/target") { reply(200, "") }
        assertEquals(302, transport.send(get("/moved")).status)
        assertEquals(listOf("GET /moved"), requests)
    }

    @Test
    fun aBodyOverTheLimitIsRefused() = runBlocking {
        on("/exact") { reply(200, "x".repeat(100)) }
        on("/over") { reply(200, "x".repeat(101)) }
        // An endless body must not be read to its end.
        on("/endless") {
            sendResponseHeaders(200, 0)
            while (true) responseBody.write(ByteArray(1024))
        }
        assertEquals(100, transport.send(get("/exact")).body.size)
        assertTrue(failure(get("/over")) is ResponseTooLargeException)
        assertTrue(failure(get("/endless")) is ResponseTooLargeException)
    }

    @Test
    fun anAnswerThatIsCutOffIsAFailure() = runBlocking {
        on("/cut") {
            sendResponseHeaders(200, 100)
            responseBody.write(ByteArray(10))
        }
        val failure = failure(get("/cut"))
        assertTrue("$failure", failure is IOException)
    }

    @Test
    fun anUnknownCertificateIsRefused() = runBlocking {
        on("/.well-known/serviceradar/mobile") { reply(200, "{}") }
        HttpsURLConnection.setDefaultSSLSocketFactory(SSLContext.getDefault().socketFactory)
        val api = ApiClient(InstallationAddress.parse(origin), transport)
        val failure = runCatching { api.discover() }.exceptionOrNull()
        assertTrue("$failure", failure is ApiException.UntrustedCertificate)
        assertEquals(emptyList<String>(), requests)
    }

    @Test
    fun onlyHttpsIsUsed() = runBlocking {
        val request = HttpRequest(Method.GET, origin.replace("https:", "http:"), emptyMap(), null, 100)
        val failure = failure(request)
        assertEquals("not an HTTPS address", failure?.message)
        assertTrue(failure is IOException)
    }

    @Test
    fun aServerThatNeverFinishesIsGivenUp() = runBlocking {
        on("/slow") {
            sendResponseHeaders(200, 0)
            while (true) {
                responseBody.write(1)
                responseBody.flush()
                Thread.sleep(20)
            }
        }
        val failure = failure(get("/slow", limit = 1_000_000), UrlConnectionTransport(Dispatchers.IO, 500.milliseconds))
        assertTrue("$failure", failure is IOException)
    }

    @Test
    fun aCancelledRequestClosesItsConnection() = runBlocking {
        val started = CountDownLatch(1)
        val closed = CountDownLatch(1)
        on("/slow") {
            sendResponseHeaders(200, 0)
            started.countDown()
            try {
                while (true) {
                    responseBody.write(1)
                    responseBody.flush()
                    Thread.sleep(20)
                }
            } catch (_: IOException) {
                closed.countDown()
            }
        }
        val request = launch(Dispatchers.Default) { transport.send(get("/slow", limit = 1_000_000)) }
        assertTrue(started.await(10, TimeUnit.SECONDS))
        withTimeout(5.seconds) { request.cancelAndJoin() }
        assertTrue(closed.await(10, TimeUnit.SECONDS))
    }

    companion object {
        private lateinit var serving: SSLContext
        private lateinit var trusting: SSLContext

        @BeforeClass
        @JvmStatic
        fun makeCertificate() {
            val file = File.createTempFile("localhost", ".p12").apply { delete() }
            val password = "password"
            val command =
                listOf(
                    "${System.getProperty("java.home")}/bin/keytool", "-genkeypair", "-alias", "localhost",
                    "-keyalg", "EC", "-dname", "CN=localhost", "-ext", "SAN=dns:localhost", "-validity", "2",
                    "-storetype", "PKCS12", "-keystore", file.path, "-storepass", password,
                )
            val keytool = ProcessBuilder(command).redirectErrorStream(true).start()
            val output = keytool.inputStream.readBytes().decodeToString()
            check(keytool.waitFor() == 0) { output }

            val own = KeyStore.getInstance(file, password.toCharArray())
            val keys = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm())
            keys.init(own, password.toCharArray())
            serving = SSLContext.getInstance("TLS").apply { init(keys.keyManagers, null, null) }

            val certificates = KeyStore.getInstance(KeyStore.getDefaultType()).apply { load(null) }
            certificates.setCertificateEntry("localhost", own.getCertificate("localhost"))
            val trust = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm())
            trust.init(certificates)
            trusting = SSLContext.getInstance("TLS").apply { init(null, trust.trustManagers, null) }
        }
    }
}
