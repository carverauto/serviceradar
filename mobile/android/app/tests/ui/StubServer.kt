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
    const val HOME = "$DASHBOARDS/authored/00000000-0000-4000-8000-000000000002"

    /** Ends every session, and forgets the faults, the favourites and the requests. */
    fun reset() {
        send("reset", "{}")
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

    /** The path of each request since the reset, from the first one, also of those that failed. */
    fun requests(): List<String> {
        val list = JSONObject(send("requests", body = null)).getJSONArray("requests")
        return List(list.length()) { list.getJSONObject(it).getString("path") }
    }

    /** The ids of the panels of [dashboard] that the app asked for since the reset, each with the inputs it sent. */
    fun panelRequests(dashboard: String): List<Pair<String, JSONObject>> {
        val list = JSONObject(send("requests", body = null)).getJSONArray("requests")
        val prefix = "$dashboard/panels/"
        return List(list.length()) { list.getJSONObject(it) }.mapNotNull { request ->
            val path = request.getString("path")
            val body = request.optJSONObject("body")
            if (path.startsWith(prefix) && path.endsWith("/data") && body != null) {
                path.removePrefix(prefix).removeSuffix("/data") to body
            } else {
                null
            }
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
