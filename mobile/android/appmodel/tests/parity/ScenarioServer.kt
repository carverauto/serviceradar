package com.serviceradar.mobile.appmodel.parity

import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.explore.SrqlText
import java.io.IOException
import java.net.URI
import java.net.URLDecoder
import java.security.cert.CertificateException
import java.util.Base64
import javax.net.ssl.SSLHandshakeException
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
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

    /** Answers that wait until the scenario lets them arrive. */
    private val held = mutableListOf<Pair<String, CompletableDeferred<Unit>>>()

    /** Called with each answer to a request for a recording. */
    var onPlayback: (JsonObject) -> Unit = {}

    /** What the scenario did not foresee. */
    val problems = mutableListOf<String>()

    fun change(byRequest: JsonObject) = answers.putAll(byRequest)

    /** Lets the oldest held answer to [request] arrive. */
    fun answer(request: String) {
        val oldest = checkNotNull(held.find { it.first == request }) { "no answer to $request is held" }
        held -= oldest
        oldest.second.complete(Unit)
    }

    /** The requests since the last call. One that an app repeats while it waits is there once. */
    fun takeSent(): JsonArray {
        val repeated = mutableSetOf<JsonElement>()
        val once = sent.filter { !isRepeated(it.jsonObject.getValue("request").text) || repeated.add(it) }
        sent.clear()
        return JsonArray(once)
    }

    private fun isRepeated(request: String) =
        request.startsWith("GET $RELAYS/") || (request.startsWith("POST $RELAYS/") && request.endsWith("/session"))

    override suspend fun send(request: HttpRequest): HttpResponse {
        val url = URI(request.url)
        val name = "${request.method} ${url.path}"
        val query = if (url.path == "/api/query") json(request) else null
        sent += query?.let { describe(name, it) } ?: describe(request, name, url.rawQuery)
        // A query can have an answer of its own, or one for what it searches.
        val text = query?.getValue("query")?.text
        val names = listOfNotNull(text?.let { "$name $it" }, text?.let { "$name in:${SrqlText.entity(it)}" }, name)
        val known = names.firstOrNull { it in answers } ?: name
        return try {
            val answer = checkNotNull(answers[known]) { "no answer to ${text.orEmpty()}" }.jsonObject
            answer["leave"]?.let { whileAnswering(it.jsonPrimitive.int) }
            val response = response(answer)
            if (answer["hold"]?.jsonPrimitive?.boolean == true) {
                CompletableDeferred<Unit>().also { held += known to it }.await()
            }
            if (name.endsWith("/playback") && response.status == CREATED) onPlayback(json(response.body))
            response
        } catch (e: CancellationException) {
            throw e
        } catch (e: RuntimeException) {
            problems += "$name: ${e.message}"
            throw IOException(e)
        }
    }

    private fun json(request: HttpRequest) = json(checkNotNull(request.body))

    private fun json(body: ByteArray) = Json.parseToJsonElement(body.decodeToString()).jsonObject

    /** Without the limit, which is not what a scenario is about. */
    private fun describe(name: String, query: JsonObject) = buildJsonObject {
        put("request", name)
        put("text", query.getValue("query"))
        query["cursor"]?.takeIf { it != JsonNull }?.let { put("cursor", it) }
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
        val (kind, value) = (answer - "status" - "leave" - "hold" - "headers").entries.single()
        val body =
            when (kind) {
                "failure" -> throw failure(value.text)
                "file" -> contract(value.text).readBytes()
                "text" -> value.text.toByteArray()
                "json" -> value.toString().toByteArray()
                "base64" -> Base64.getDecoder().decode(value.text)
                else -> error("unknown answer $kind")
            }
        val headers = answer["headers"]?.jsonObject.orEmpty().mapValues { it.value.text }
        return HttpResponse(status, headers, body)
    }

    private fun failure(name: String): IOException = when (name) {
        "offline" -> IOException("no route")

        // As the platform reports it.
        "untrusted_certificate" -> SSLHandshakeException("refused").apply { initCause(CertificateException()) }

        else -> error("unknown failure $name")
    }

    private companion object {
        const val OK = 200
        const val CREATED = 201
        const val RELAYS = "/api/camera-relay-sessions"
    }
}
