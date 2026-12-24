package com.serviceradar.mobile.core

/** One request. It has no `toString` on purpose: headers and body can hold tokens. */
class HttpRequest(
    val method: Method,
    val url: String,
    val headers: Map<String, String>,
    val body: ByteArray?,
    val maxResponseBytes: Int,
    /** Changes nothing on the server, so the app may give it up and send it again. */
    val isRead: Boolean = method == Method.GET,
) {
    enum class Method { GET, POST }
}

class HttpResponse(val status: Int, private val headers: Map<String, String>, val body: ByteArray) {
    /** Header names are case-insensitive. */
    fun header(name: String): String? = headers.entries.firstOrNull { it.key.equals(name, ignoreCase = true) }?.value
}

/** The body is longer than [HttpRequest.maxResponseBytes]. */
class ResponseTooLargeException : Exception("response too large")

/**
 * Sends one HTTPS request. The app implements this with the platform's HTTP stack.
 *
 * An implementation:
 * - MUST NOT follow redirects. It returns the 3xx response as it is. A followed
 *   redirect could carry the bearer token to another host.
 * - MUST stop reading and throw [ResponseTooLargeException] once the body is longer
 *   than [HttpRequest.maxResponseBytes].
 * - MUST throw [java.io.IOException] when no complete response arrives, also on a timeout.
 *   For a refused certificate it passes on the platform's exception with its causes.
 * - MUST NOT write headers or bodies to logs, and MUST NOT ignore certificate errors.
 */
fun interface HttpTransport {
    suspend fun send(request: HttpRequest): HttpResponse
}
