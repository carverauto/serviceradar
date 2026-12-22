package com.serviceradar.mobile.uitests

import java.net.HttpURLConnection
import java.net.URL

/** The stub server on the computer, behind a port of the phone. See `mobile/stubserver/stub_server.py`. */
object StubServer {
    const val ADDRESS = "localhost:8443"

    /** The same server under a second name, which the app takes for another installation. */
    const val OTHER_ADDRESS = "127.0.0.1:8443"

    /** Nothing listens there. */
    const val DEAD_ADDRESS = "localhost:9"

    const val DASHBOARDS = "/api/mobile/v1/dashboards"
    const val HOME = "$DASHBOARDS/authored/00000000-0000-4000-8000-000000000002"

    /** Ends every session, and forgets the faults and favourites. */
    fun reset() = post("reset", "{}")

    /** Makes requests to [path] fail with 503: the next one, or [always] all of them. */
    fun fail(path: String, retryAfter: Int? = null, always: Boolean = false) {
        val fields =
            listOfNotNull(
                """"path": "$path", "status": 503""",
                retryAfter?.let { """"retry_after": $it""" },
                """"times": 1""".takeIf { !always },
            )
        post("faults", fields.joinToString(prefix = "{", postfix = "}"))
    }

    private fun post(command: String, body: String) {
        val connection = URL("https://$ADDRESS/_stub/$command").openConnection() as HttpURLConnection
        try {
            connection.doOutput = true
            connection.outputStream.use { it.write(body.toByteArray()) }
            check(connection.responseCode == HttpURLConnection.HTTP_OK) { "$command: ${connection.responseCode}" }
        } finally {
            connection.disconnect()
        }
    }
}
