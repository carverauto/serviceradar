package com.serviceradar.mobile.core

import com.serviceradar.mobile.core.HttpRequest.Method
import java.io.IOException
import java.net.URLEncoder
import java.security.cert.CertificateException
import javax.net.ssl.SSLPeerUnverifiedException
import kotlinx.serialization.json.JsonObject

/** A request for [ApiClient.answer]. The [type] is the media type of a file it asks for. */
class ApiCall(
    val method: Method,
    val path: ServerPath,
    val query: Map<String, String> = emptyMap(),
    val body: JsonObject? = null,
    val type: String? = null,
    val maxResponseBytes: Int = MAX_RESPONSE_BYTES,
) {
    companion object {
        const val MAX_RESPONSE_BYTES = 8 * 1024 * 1024
    }
}

/** Sends requests to one installation and turns failures into [ApiException]. */
class ApiClient(private val address: InstallationAddress, private val transport: HttpTransport) {
    /**
     * Reads the discovery document.
     *
     * @throws IncompatibleInstallationException when the host is not a ServiceRadar
     *   installation this app can work with.
     */
    suspend fun discover(): Discovery {
        val response = send(Method.GET, Discovery.PATH, emptyMap(), null, maxResponseBytes = MAX_DISCOVERY_BYTES)
        response.throwIfUnavailable()
        // A missing page, a redirect or a login page all mean the same here.
        return Discovery.decode(if (response.status == OK) response.body else ByteArray(0))
    }

    /** An answer of 401 is reported as [ApiException.Unexpected]; [Session] acts on it. */
    suspend fun get(path: ServerPath, accessToken: String, query: Map<String, String> = emptyMap()): ByteArray =
        send(Method.GET, path, bearer(accessToken), null, query).bodyIfOk()

    /** Reports an answer of 401 as [get] does. */
    suspend fun postJson(path: ServerPath, accessToken: String, body: JsonObject): ByteArray {
        val headers = bearer(accessToken) + ("Content-Type" to "application/json")
        return send(Method.POST, path, headers, body.toString().toByteArray()).bodyIfOk()
    }

    /**
     * Sends [body] and asks for a file of the media [type]. Returns every answer except 401, because the
     * body of another one can say why there is no file. [bodyIfOk] turns the others into an [ApiException].
     */
    suspend fun postForFile(
        path: ServerPath,
        accessToken: String,
        body: JsonObject,
        type: String,
        maxResponseBytes: Int,
    ): HttpResponse = answer(ApiCall(Method.POST, path, emptyMap(), body, type, maxResponseBytes), accessToken)

    /** Returns every answer to [call] except 401, for a caller that acts on the others. */
    suspend fun answer(call: ApiCall, accessToken: String): HttpResponse {
        var headers = bearer(accessToken)
        if (call.body != null) headers = headers + ("Content-Type" to "application/json")
        if (call.type != null) headers = headers + ("Accept" to "${call.type}, application/json")
        val bytes = call.body?.toString()?.toByteArray()
        val response = send(call.method, call.path, headers, bytes, call.query, call.maxResponseBytes)
        if (response.status == UNAUTHORIZED) throw ApiException.Unexpected(response.status)
        return response
    }

    internal suspend fun postForm(path: ServerPath, fields: Map<String, String>): HttpResponse {
        val headers = mapOf("Content-Type" to "application/x-www-form-urlencoded")
        return send(Method.POST, path, headers, formEncode(fields).toByteArray())
    }

    private fun bearer(accessToken: String) = mapOf("Authorization" to "Bearer $accessToken")

    private suspend fun send(
        method: Method,
        path: ServerPath,
        headers: Map<String, String>,
        body: ByteArray?,
        query: Map<String, String> = emptyMap(),
        maxResponseBytes: Int = ApiCall.MAX_RESPONSE_BYTES,
    ): HttpResponse {
        val url = path.on(address)
        val request =
            HttpRequest(
                method,
                if (query.isEmpty()) url else "$url?${formEncode(query)}",
                mapOf("Accept" to "application/json") + headers,
                body,
                maxResponseBytes,
            )
        val response =
            try {
                transport.send(request)
            } catch (e: IOException) {
                throw if (refusesCertificate(e)) ApiException.UntrustedCertificate(e) else ApiException.Offline(e)
            } catch (e: ResponseTooLargeException) {
                throw ApiException.Unexpected(null, e)
            }
        if (response.body.size > maxResponseBytes) throw ApiException.Unexpected(response.status)
        return response
    }

    /** Other TLS failures count as offline: Android also reports a broken connection as one. */
    private fun refusesCertificate(failure: IOException): Boolean = generateSequence<Throwable>(failure) { it.cause }
        .any { it is CertificateException || it is SSLPeerUnverifiedException }

    private companion object {
        /** Room for the page of another web server, so that it is read and seen for what it is. */
        const val MAX_DISCOVERY_BYTES = 1024 * 1024
    }
}

private const val OK = 200
private const val BAD_REQUEST = 400
private const val UNAUTHORIZED = 401
private const val FORBIDDEN = 403
private const val NOT_FOUND = 404
private const val TOO_MANY_REQUESTS = 429
private const val FIRST_SERVER_ERROR = 500

/** A longer pause is a mistake. The user should not have to wait for days. */
private const val MAX_RETRY_AFTER_SECONDS = 3600L

/** @throws ApiException when the answer is not a plain success. */
fun HttpResponse.bodyIfOk(): ByteArray {
    throwIfUnavailable()
    when (status) {
        OK -> return body
        BAD_REQUEST -> throw ApiException.Rejected(parseObject(body)?.string("error"))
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

private fun formEncode(fields: Map<String, String>): String =
    fields.entries.joinToString("&") { (name, value) -> "${formEncode(name)}=${formEncode(value)}" }

/** Form encoding. The overload that takes a Charset needs Android API 33. */
internal fun formEncode(text: String): String = URLEncoder.encode(text, "UTF-8")
