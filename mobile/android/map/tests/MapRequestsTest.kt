package com.serviceradar.mobile.map

import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.SocketException
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import okhttp3.Call
import okhttp3.Callback
import okhttp3.Request
import okhttp3.Response
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** Against a real server on this machine, with the calls that MapLibre makes. */
class MapRequestsTest {
    private val server = HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0)
    private val threads = Executors.newCachedThreadPool()
    private val asked = CopyOnWriteArrayList<String>()
    private val lock = MutableStateFlow("open")
    private val requests = MapRequests(lock, "open")
    private val app = CoroutineScope(Dispatchers.Default)

    @Before
    fun start() {
        server.executor = threads
        server.start()
        app.launch { requests.endWhenClosed() }
    }

    @After
    fun stop() {
        app.cancel()
        server.stop(0)
        threads.shutdownNow()
    }

    private fun on(path: String, answer: HttpExchange.() -> Unit) {
        server.createContext(path) {
            asked += path
            it.answer()
        }
    }

    private fun ask(path: String): CompletableFuture<String> {
        val answer = CompletableFuture<String>()
        val request = Request.Builder().url("http://localhost:${server.address.port}$path").build()
        requests.calls.newCall(request).enqueue(
            object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    answer.completeExceptionally(e)
                }

                override fun onResponse(call: Call, response: Response) {
                    answer.complete("${response.code} ${response.header("ETag")} ${response.body?.string()}")
                }
            },
        )
        return answer
    }

    /** MapLibre tries again after a [SocketException], and never after most others. */
    private fun assertEndsAsWithoutConnection(answer: CompletableFuture<String>) {
        val failure = assertThrows(ExecutionException::class.java) { answer.get(PATIENCE_SECONDS, TimeUnit.SECONDS) }
        assertTrue("$failure", failure.cause is SocketException)
    }

    @Test
    fun anOpenAppAsksAndALockedOneDoesNot() {
        on("/tile") {
            responseHeaders.add("ETag", "e-1")
            sendResponseHeaders(200, 4)
            responseBody.use { it.write("land".toByteArray()) }
        }
        lock.value = "locked"
        assertEndsAsWithoutConnection(ask("/tile"))
        assertEquals(emptyList<String>(), asked)

        lock.value = "open"
        assertEquals("200 e-1 land", ask("/tile").get(PATIENCE_SECONDS, TimeUnit.SECONDS))
    }

    @Test
    fun whatIsUnderWayEndsWhenTheUserLeaves() {
        val isUnderWay = CountDownLatch(1)
        on("/slow") {
            sendResponseHeaders(200, 100)
            responseBody.write(1)
            responseBody.flush()
            isUnderWay.countDown()
        }
        val answer = ask("/slow")
        assertTrue(isUnderWay.await(PATIENCE_SECONDS, TimeUnit.SECONDS))
        lock.value = "away"
        assertEndsAsWithoutConnection(answer)
    }

    private companion object {
        const val PATIENCE_SECONDS = 20L
    }
}
