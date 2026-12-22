package com.serviceradar.mobile.core

import java.net.URI
import java.net.URISyntaxException

/**
 * The address of a ServiceRadar installation, reduced to its HTTPS origin.
 *
 * Users type a bare host or paste a page URL. Both reduce to the same origin,
 * so one installation is never saved twice.
 */
@JvmInline
value class InstallationAddress private constructor(val origin: String) {
    enum class Problem { EMPTY, INSECURE_SCHEME, EMBEDDED_CREDENTIALS, INVALID }

    class ParseException(val problem: Problem) : IllegalArgumentException(problem.name)

    companion object {
        private const val DEFAULT_PORT = 443
        private const val MAX_PORT = 65535

        /** @throws ParseException when [input] is not the address of an HTTPS origin. */
        fun parse(input: String): InstallationAddress {
            val text = input.trim()
            if (text.isEmpty()) refuse(Problem.EMPTY)

            val uri = parseUri(if ("://" in text) text else "https://$text")
            if (!uri.scheme.equals("https", ignoreCase = true)) refuse(Problem.INSECURE_SCHEME)
            if (uri.rawUserInfo != null) refuse(Problem.EMBEDDED_CREDENTIALS)
            // The host is null when the authority is not a plain host and port.
            val host = uri.host?.lowercase() ?: refuse(Problem.INVALID)

            return when (val port = uri.port) {
                -1, DEFAULT_PORT -> InstallationAddress("https://$host")
                in 1..MAX_PORT -> InstallationAddress("https://$host:$port")
                else -> refuse(Problem.INVALID)
            }
        }

        private fun parseUri(text: String): URI =
            try {
                URI(text)
            } catch (_: URISyntaxException) {
                refuse(Problem.INVALID)
            }

        private fun refuse(problem: Problem): Nothing = throw ParseException(problem)
    }
}
