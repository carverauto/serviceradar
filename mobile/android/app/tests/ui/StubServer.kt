package com.serviceradar.mobile.uitests

import java.net.HttpURLConnection
import java.net.URL
import org.json.JSONArray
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

    /** Continued with the ID of an alert and an action. */
    const val ALERTS = "/api/mobile/v1/alerts"

    /** A live camera opens with a request to it. */
    const val LIVE = "/api/camera-relay-sessions"

    /** The ID of the camera "SITE01 entrance". */
    const val ENTRANCE = "00000000-0000-4000-8000-600000000001"

    /** A request of the app. [body] is null when it had none. */
    class Received(val path: String, val body: JSONObject?)

    /**
     * A live session of the app. It [isWatched] once the app has a viewer in it, and [isClosed] when the app
     * closed both, each of them once.
     */
    class LiveSession(val isWatched: Boolean, val isClosed: Boolean)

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

    /** Another state of the installation, with a [story] that the server knows. The app shows it when it asks again. */
    fun tell(story: String) {
        send("story", """{"name": "$story"}""")
    }

    /** Changes live view by a [name] that the server knows, until a reset. */
    fun changeLive(name: String, value: Any) {
        send("live", """{"$name": $value}""")
    }

    fun removeCamera(id: String) {
        send("cameras/remove", """{"camera_source_id": "$id"}""")
    }

    /** All since the reset from the first one. */
    fun live(): List<LiveSession> =
        objects(JSONObject(send("live", body = null)).getJSONArray("sessions")).map { session ->
            val viewers = objects(session.getJSONArray("viewers"))
            LiveSession(
                isWatched = viewers.any { it.getBoolean("open") },
                isClosed = (viewers + session).all { !it.getBoolean("open") && it.getInt("closes") == 1 },
            )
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
    fun requests(): List<Received> = objects(JSONObject(send("requests", body = null)).getJSONArray("requests"))
        .map { Received(it.getString("path"), it.optJSONObject("body")) }

    /** How often the app sent the [action] for an alert. */
    fun countOf(action: String): Int = requests().count { it.path.startsWith(ALERTS) && it.path.endsWith("/$action") }

    /** The page of each request for the lists of one [entity], from the oldest. The first page is null. */
    fun pagesOf(entity: String): List<String?> = requests().filter { it.path == QUERY }.mapNotNull { it.body }
        .filter { it.getString("query").startsWith("in:$entity ") }
        .map { if (it.isNull("cursor")) null else it.getString("cursor") }

    private fun objects(list: JSONArray): List<JSONObject> = List(list.length(), list::getJSONObject)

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
