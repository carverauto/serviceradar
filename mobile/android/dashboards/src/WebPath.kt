package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.core.ServerPath

/** A page of the web interface to open in the browser. It always stays on the installation. */
class WebPath private constructor(private val path: ServerPath, private val query: String) {
    fun on(address: InstallationAddress): String = path.on(address) + query

    companion object {
        /** With "%" escapes, which only the path must not hold. */
        private val QUERY = Regex("""[A-Za-z0-9._~!$&'()*+,;=:@/?%-]*""")
        private val BROKEN_ESCAPE = Regex("%(?![0-9A-Fa-f]{2})")
        private val ID = Regex("[A-Za-z0-9_-][A-Za-z0-9._:@+,=-]*")

        /** Whether [text] can stand in a path. The rows come from many sources, and a link must lead where it says. */
        fun isId(text: String): Boolean = ID.matches(text)

        /** The page of one thing, such as "/devices/device-1". Null when [id] is not an ID. */
        fun of(directory: String, id: String): WebPath? = if (isId(id)) parse("$directory/$id") else null

        /** Returns null when [text] is not a plain path, with or without a query. */
        fun parse(text: String): WebPath? {
            val path = ServerPath.parse(text.substringBefore('?')) ?: return null
            val query = text.substring(path.value.length)
            return if (QUERY.matches(query) && !BROKEN_ESCAPE.containsMatchIn(query)) WebPath(path, query) else null
        }
    }
}
