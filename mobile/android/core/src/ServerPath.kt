package com.serviceradar.mobile.core

import java.net.URI
import java.net.URISyntaxException

/**
 * An absolute path on the installation.
 *
 * It can hold no scheme, host, query or fragment, so joining it to an origin
 * always stays on that origin.
 */
@JvmInline
value class ServerPath private constructor(val value: String) {
    fun on(address: InstallationAddress): String = address.origin + value

    companion object {
        /**
         * Returns null when [text] is anything but a plain path that starts with one "/".
         * A "%" is refused, because a proxy may decode it to another path.
         */
        fun parse(text: String): ServerPath? {
            if (!text.startsWith("/") || text.any { it !in '!'..'~' || it == '%' }) return null
            val uri =
                try {
                    URI(text)
                } catch (_: URISyntaxException) {
                    return null
                }
            // "//host/path" has a different path, and so does a text with a query.
            return if (uri.rawPath == text) ServerPath(text) else null
        }
    }
}
