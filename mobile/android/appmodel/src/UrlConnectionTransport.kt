package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.ResponseTooLargeException
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.URI
import javax.net.ssl.HttpsURLConnection
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** Sends requests with the platform's own HTTPS client, so the phone's certificate settings apply. */
class UrlConnectionTransport(private val io: CoroutineDispatcher, private val timeout: Duration = 60.seconds) :
    HttpTransport {
    override suspend fun send(request: HttpRequest): HttpResponse =
        // The timeouts of the connection do not stop a server that sends one byte at a time.
        withTimeoutOrNull(timeout) { exchange(request) } ?: throw IOException("no complete answer in time")

    private suspend fun exchange(request: HttpRequest): HttpResponse {
        // The first connection loads the certificate authorities of the phone from its storage.
        val connection =
            withContext(io) { URI(request.url).toURL().openConnection() } as? HttpsURLConnection
                ?: throw IOException("not an HTTPS address")
        return suspendCancellableCoroutine { caller ->
            // Ends a blocking call below. When it comes too early or gets stuck, the reading loop ends the exchange.
            caller.invokeOnCancellation { io.dispatch(caller.context) { connection.disconnect() } }
            io.dispatch(caller.context) {
                if (caller.isActive) caller.resumeWith(runCatching { connection.exchange(request, caller::isActive) })
            }
        }
    }

    private fun HttpsURLConnection.exchange(request: HttpRequest, isWanted: () -> Boolean): HttpResponse = try {
        requestMethod = request.method.name
        instanceFollowRedirects = false
        useCaches = false
        connectTimeout = CONNECT_MILLIS
        readTimeout = READ_MILLIS
        request.headers.forEach(::setRequestProperty)
        request.body?.let { body ->
            doOutput = true
            // The platform does not send a streamed body a second time on its own.
            setFixedLengthStreamingMode(body.size)
            outputStream.use { it.write(body) }
        }
        answer(request.maxResponseBytes, isWanted)
    } catch (e: Exception) {
        disconnect()
        // The platform's client reports some broken answers as programming errors.
        throw if (e is RuntimeException) IOException(e) else e
    }

    private fun HttpsURLConnection.answer(limit: Int, isWanted: () -> Boolean): HttpResponse {
        val status = responseCode
        if (status < 0) throw IOException("not an HTTP answer")
        val stream = if (status >= FIRST_ERROR) errorStream else inputStream
        val body = stream?.use { it.readAtMost(limit, isWanted) } ?: ByteArray(0)
        if (body.size < contentLengthLong) throw IOException("the answer was cut off")
        // The status line has no name.
        val headers = headerFields.filterKeys { it != null }.mapValues { (_, values) -> values.joinToString(", ") }
        return HttpResponse(status, headers, body)
    }

    private fun InputStream.readAtMost(limit: Int, isWanted: () -> Boolean): ByteArray {
        val body = ByteArrayOutputStream()
        val buffer = ByteArray(BUFFER_BYTES)
        while (true) {
            val count = read(buffer)
            if (count < 0) return body.toByteArray()
            if (!isWanted()) throw IOException("cancelled")
            if (body.size() + count > limit) throw ResponseTooLargeException()
            body.write(buffer, 0, count)
        }
    }

    private companion object {
        const val CONNECT_MILLIS = 15_000
        const val READ_MILLIS = 30_000
        const val FIRST_ERROR = 400
        const val BUFFER_BYTES = 8 * 1024
    }
}
