package com.serviceradar.mobile.appmodel.parity

import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import java.io.IOException
import java.net.URI
import java.net.URLDecoder
import java.security.cert.CertificateException
import javax.net.ssl.SSLHandshakeException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

/** Gives the answers of a scenario and remembers what the app sent. */
class ScenarioServer : HttpTransport {
    private val answers = mutableMapOf<String, JsonElement>()
    private val sent = mutableListOf<JsonElement>()

    /** The user leaves the app for so many seconds before an answer arrives. */
    var whileAnswering: (Int) -> Unit = {}

    /** What the scenario did not foresee. */
    val problems = mutableListOf<String>()

    fun change(byRequest: JsonObject) = answers.putAll(byRequest)

    /** The requests since the last call. */
    fun takeSent(): JsonArray = JsonArray(sent.toList()).also { sent.clear() }

    override suspend fun send(request: HttpRequest): HttpResponse {
        val url = URI(request.url)
        val name = "${request.method} ${url.path}"
        sent += describe(request, name, url.rawQuery)
        return try {
            val answer = checkNotNull(answers[name]) { "no answer" }.jsonObject
            answer["leave"]?.let { whileAnswering(it.jsonPrimitive.int) }
            response(answer)
        } catch (e: RuntimeException) {
            problems += "$name: ${e.message}"
            throw IOException(e)
        }
    }

    private fun describe(request: HttpRequest, name: String, query: String?) = buildJsonObject {
        put("request", name)
        query?.let { put("query", decodeForm(it)) }
        request.body?.decodeToString()?.let {
            val isJson = request.headers["Content-Type"] == "application/json"
            if (isJson) put("json", Json.parseToJsonElement(it)) else put("form", decodeForm(it))
        }
    }

    /** Without the code verifier, which is random. */
    private fun decodeForm(encoded: String) = JsonObject(
        encoded.split("&")
            .associate { it.substringBefore("=") to URLDecoder.decode(it.substringAfter("="), "UTF-8") }
            .minus("code_verifier")
            .mapValues { JsonPrimitive(it.value) },
    )

    private fun response(answer: JsonObject): HttpResponse {
        val status = answer["status"]?.jsonPrimitive?.int ?: OK
        val (kind, value) = (answer - "status" - "leave").entries.single()
        val body =
            when (kind) {
                "failure" -> throw failure(value.text)
                "file" -> contract(value.text).readBytes()
                "text" -> value.text.toByteArray()
                "json" -> value.toString().toByteArray()
                else -> error("unknown answer $kind")
            }
        return HttpResponse(status, emptyMap(), body)
    }

    private fun failure(name: String): IOException = when (name) {
        "offline" -> IOException("no route")

        // As the platform reports it.
        "untrusted_certificate" -> SSLHandshakeException("refused").apply { initCause(CertificateException()) }

        else -> error("unknown failure $name")
    }

    private companion object {
        const val OK = 200
    }
}
