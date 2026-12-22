package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.HttpRequest.Method
import java.io.IOException
import java.net.URLEncoder
import java.security.cert.CertificateException
import javax.net.ssl.SSLPeerUnverifiedException

/** Sends requests to one installation and turns failures into [ApiException]. */
class ApiClient(private val address: InstallationAddress, private val transport: HttpTransport) {
    /**
     * Reads the discovery document.
     *
     * @throws IncompatibleInstallationException when the host is not a ServiceRadar
     *   installation this app can work with.
     */
    suspend fun discover(): Discovery {
        val response = send(Method.GET, Discovery.PATH, emptyMap(), null)
        response.throwIfUnavailable()
        // A missing page, a redirect or a login page all mean the same here.
        return Discovery.decode(if (response.status == OK) response.body else ByteArray(0))
    }

    /** An answer of 401 is reported as [ApiException.Unexpected]; [Session] acts on it. */
    suspend fun get(path: ServerPath, accessToken: String): ByteArray =
        send(Method.GET, path, mapOf("Authorization" to "Bearer $accessToken"), null).bodyIfOk()

    internal suspend fun postForm(path: ServerPath, fields: Map<String, String>): HttpResponse {
        val headers = mapOf("Content-Type" to "application/x-www-form-urlencoded")
        val body = fields.entries.joinToString("&") { (name, value) -> "$name=${formEncode(value)}" }
        return send(Method.POST, path, headers, body.toByteArray())
    }

    private suspend fun send(
        method: Method,
        path: ServerPath,
        headers: Map<String, String>,
        body: ByteArray?,
    ): HttpResponse {
        val request =
            HttpRequest(
                method,
                path.on(address),
                headers + ("Accept" to "application/json"),
                body,
                MAX_RESPONSE_BYTES,
            )
        val response =
            try {
                transport.send(request)
            } catch (e: IOException) {
                throw if (refusesCertificate(e)) ApiException.UntrustedCertificate(e) else ApiException.Offline(e)
            } catch (e: ResponseTooLargeException) {
                throw ApiException.Unexpected(null, e)
            }
        if (response.body.size > MAX_RESPONSE_BYTES) throw ApiException.Unexpected(response.status)
        return response
    }

    /** Other TLS failures count as offline: Android also reports a broken connection as one. */
    private fun refusesCertificate(failure: IOException): Boolean =
        generateSequence<Throwable>(failure) { it.cause }
            .any { it is CertificateException || it is SSLPeerUnverifiedException }

    private companion object {
        const val MAX_RESPONSE_BYTES = 4 * 1024 * 1024
    }
}

private const val OK = 200
private const val FORBIDDEN = 403
private const val NOT_FOUND = 404
private const val TOO_MANY_REQUESTS = 429
private const val FIRST_SERVER_ERROR = 500

/** A longer pause is a mistake. The user should not have to wait for days. */
private const val MAX_RETRY_AFTER_SECONDS = 3600L

internal fun HttpResponse.bodyIfOk(): ByteArray {
    throwIfUnavailable()
    when (status) {
        OK -> return body
        FORBIDDEN -> throw ApiException.Forbidden()
        NOT_FOUND -> throw ApiException.NotFound()
        else -> throw ApiException.Unexpected(status)
    }
}

private fun HttpResponse.throwIfUnavailable() {
    if (status == TOO_MANY_REQUESTS || status >= FIRST_SERVER_ERROR) {
        val seconds = header("Retry-After")?.toLongOrNull()?.takeIf { it >= 0 }
        throw ApiException.ServerUnavailable(seconds?.coerceAtMost(MAX_RETRY_AFTER_SECONDS))
    }
}

/** Form encoding. The overload that takes a Charset needs Android API 33. */
internal fun formEncode(text: String): String = URLEncoder.encode(text, "UTF-8")
