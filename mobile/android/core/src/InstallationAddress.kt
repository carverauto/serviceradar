package com.serviceradar.mobile.core

import java.net.IDN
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

        /** Group 1 is the host, without user info and port. */
        private val HOST = Regex("""^[^/?#]*://(?:[^/?#]*@)?([^/?#@:]*)""")

        private val ASCII_HOST = Regex("[A-Za-z0-9._-]+")

        /** [IDN] reads these letters as others, "ß" as "ss", which can be somebody else's host. */
        private const val AMBIGUOUS = "ßς\u200C\u200D"

        /** @throws ParseException when [input] is not the address of an HTTPS origin. */
        fun parse(input: String): InstallationAddress {
            val text = input.trim()
            if (text.isEmpty()) refuse(Problem.EMPTY)

            val url = withAsciiHost(if ("://" in text) text else "https://$text")
            val written = HOST.find(url)?.groups?.get(1)
            // DNS allows "_" and [URI] does not, so it reads a letter in its place.
            val uri = parseUri(written?.let { url.replaceRange(it.range, it.value.replace('_', 'x')) } ?: url)
            if (!uri.scheme.equals("https", ignoreCase = true)) refuse(Problem.INSECURE_SCHEME)
            if (uri.rawUserInfo != null) refuse(Problem.EMBEDDED_CREDENTIALS)
            // The host is null when the authority is not a plain host and port.
            val read = uri.host ?: refuse(Problem.INVALID)
            val host = (written?.value?.takeIf { '_' in it } ?: read).lowercase()

            return when (val port = uri.port) {
                -1, DEFAULT_PORT -> InstallationAddress("https://$host")
                in 1..MAX_PORT -> InstallationAddress("https://$host:$port")
                else -> refuse(Problem.INVALID)
            }
        }

        /** Gives a host such as "bücher.example.com" its "xn--" form. [URI] reads only ASCII hosts. */
        private fun withAsciiHost(url: String): String {
            val host = HOST.find(url)?.groups?.get(1) ?: return url
            if (host.value.all { it < '\u0080' }) return url
            if (host.value.lowercase().any { it in AMBIGUOUS }) refuse(Problem.INVALID)
            val ascii =
                try {
                    IDN.toASCII(host.value)
                } catch (_: IllegalArgumentException) {
                    refuse(Problem.INVALID)
                }
            // Some letters turn into others that end a host, such as a wide "/".
            if (!ASCII_HOST.matches(ascii)) refuse(Problem.INVALID)
            return url.replaceRange(host.range, ascii)
        }

        private fun parseUri(text: String): URI = try {
            URI(text)
        } catch (_: URISyntaxException) {
            refuse(Problem.INVALID)
        }

        private fun refuse(problem: Problem): Nothing = throw ParseException(problem)
    }
}
