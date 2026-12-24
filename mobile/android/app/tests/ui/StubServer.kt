package com.serviceradar.mobile.uitests

import java.net.HttpURLConnection
import java.net.URL
import org.json.JSONObject

/** The stub server on the computer, behind a port of the phone. See `mobile/stubserver/stub_server.py`. */
object StubServer {
    const val ADDRESS = "localhost:8443"

    /** The same server under a second name, which the app takes for another installation. */
    const val OTHER_ADDRESS = "127.0.0.1:8443"

    /** Nothing listens there. */
    const val DEAD_ADDRESS = "localhost:9"

    /** What the user may do. The app asks for it whenever it comes back to the screen. */
    const val BOOTSTRAP = "/api/mobile/v1/bootstrap"
    const val DASHBOARDS = "/api/mobile/v1/dashboards"
    private const val QUERY = "/api/query"
    const val HOME = "$DASHBOARDS/authored/00000000-0000-4000-8000-000000000002"

    /** The start of the path of every tile, and the path of a fault for all of them. */
    const val TILES = "/tiles/"

    /** Continued with the ID of an alert and an action. */
    const val ALERTS = "/api/mobile/v1/alerts"

    /** A request of the app. [body] is null when it had none. */
    class Received(val path: String, val body: JSONObject?)

    /** The path that a fault needs to hit only the queries of one [entity], or only its page at the [cursor]. */
    fun queriesOf(entity: String, cursor: String? = null) =
        "$QUERY in:$entity" + cursor?.let { " cursor:$it" }.orEmpty()

    /** Ends every session, and forgets the faults, the favourites, the requests and the changes of alerts. */
    fun reset() {
        send("reset", "{}")
    }

    /** Gives the installation StarRocks, and with it flows, until a reset. */
    fun addStarRocks() {
        send("starrocks", "{}")
    }

    /** Makes requests to [path] fail with 503: the next one, or [always] all of them. */
    fun fail(path: String, retryAfter: Int? = null, always: Boolean = false) {
        val fields =
            listOfNotNull(
                """"path": "$path", "status": 503""",
                retryAfter?.let { """"retry_after": $it""" },
                """"times": 1""".takeIf { !always },
            )
        send("faults", fields.joinToString(prefix = "{", postfix = "}"))
    }

    /** All since the reset from the first one, also those that failed. */
    fun requests(): List<Received> {
        val list = JSONObject(send("requests", body = null)).getJSONArray("requests")
        return List(list.length()) { index ->
            list.getJSONObject(index).let { Received(it.getString("path"), it.optJSONObject("body")) }
        }
    }

    /** The page of each request for the lists of one [entity], from the oldest. The first page is null. */
    fun pagesOf(entity: String): List<String?> = requests().filter { it.path == QUERY }.mapNotNull { it.body }
        .filter { it.getString("query").startsWith("in:$entity ") }
        .map { if (it.isNull("cursor")) null else it.getString("cursor") }

    /** The ids of the panels of [dashboard] that the app asked for since the reset, each with the inputs it sent. */
    fun panelRequests(dashboard: String): List<Pair<String, JSONObject>> {
        val prefix = "$dashboard/panels/"
        return requests().mapNotNull { request ->
            request.body
                ?.takeIf { request.path.startsWith(prefix) && request.path.endsWith("/data") }
                ?.let { request.path.removePrefix(prefix).removeSuffix("/data") to it }
        }
    }

    /** With a [body] it is a POST. Returns the answer. */
    private fun send(command: String, body: String?): String {
        val connection = URL("https://$ADDRESS/_stub/$command").openConnection() as HttpURLConnection
        try {
            if (body != null) {
                connection.doOutput = true
                connection.outputStream.use { it.write(body.toByteArray()) }
            }
            check(connection.responseCode == HttpURLConnection.HTTP_OK) { "$command: ${connection.responseCode}" }
            return connection.inputStream.bufferedReader().readText()
        } finally {
            connection.disconnect()
        }
    }
}
