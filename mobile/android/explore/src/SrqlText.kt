package com.serviceradar.mobile.explore

/** Takes the text of a query apart, and writes values into one. The server reads it by the same rules. */
object SrqlText {
    private const val QUOTES = "\"'`"

    /** The server takes only these off a value. */
    private val OUTER_QUOTES = setOf('"', '\'')

    /**
     * The parts between white space. White space in quotes or brackets does not count, and an open
     * quote or bracket runs to the end.
     */
    fun tokens(text: String): List<String> = split(text) { it.isWhitespace() }

    /** The entries of a list such as `(up,"not known")`, or null when [value] is not a list. */
    internal fun entries(value: String): List<String>? {
        val isList = value.length >= 2 && value.first() == '(' && value.last() == ')'
        return if (isList) split(value.substring(1, value.length - 1)) { it == ',' } else null
    }

    private fun split(text: String, isSeparator: (Char) -> Boolean): List<String> {
        val parts = mutableListOf<String>()
        val part = StringBuilder()
        var quote: Char? = null
        var isEscaped = false
        var depth = 0
        for (char in text) {
            if (quote == null && depth == 0 && isSeparator(char)) {
                parts += part.toString()
                part.clear()
                continue
            }
            part.append(char)
            when {
                isEscaped -> isEscaped = false

                quote != null -> if (char == '\\') {
                    isEscaped = true
                } else if (char == quote) {
                    quote = null
                }

                char in QUOTES -> quote = char

                char == '(' || char == '[' -> depth++

                char == ')' || char == ']' -> depth = maxOf(0, depth - 1)
            }
        }
        parts += part.toString()
        return parts.map { it.trim() }.filter { it.isNotEmpty() }
    }

    /** [value] as the query must hold it, whatever a user or a row put into it. */
    fun quoted(value: String): String = "\"" + value.replace("\\", "\\\\").replace("\"", "\\\"") + "\""

    /** The value of [token] without its quotes, or null when it has no quotes around all of it. */
    fun value(token: String): String? = unquoted(token.substringAfter(':', ""))

    internal fun unquoted(text: String): String? {
        val quote = text.firstOrNull()
        if (text.length < 2 || quote !in OUTER_QUOTES || text.last() != quote) return null
        val value = StringBuilder()
        var isEscaped = false
        for (char in text.substring(1, text.length - 1)) {
            when {
                isEscaped -> {
                    value.append(char)
                    isEscaped = false
                }

                char == '\\' -> isEscaped = true

                char == quote -> return null

                else -> value.append(char)
            }
        }
        return if (isEscaped) null else value.toString()
    }

    /** What stands before the ":". Names are the same in upper and lower case. */
    internal fun key(token: String): String = token.substringBefore(':').trim().lowercase()

    /** The name of what the query searches, or null when it says none. The last one counts. */
    fun entity(text: String): String? = last(text, "in")?.lowercase()?.ifEmpty { null }

    /** How many rows the query itself asks for. */
    fun limit(text: String): Int? = last(text, "limit")?.toBigIntegerOrNull()?.let {
        if (it.bitLength() < Int.SIZE_BITS) it.toInt() else Int.MAX_VALUE
    }?.takeIf { it > 0 }

    /** Whether the query answers with something else than the rows it searches. */
    internal fun isSummary(text: String): Boolean = tokens(text).any { ':' in it && key(it) in SUMMARIES }

    internal fun hasBuckets(text: String): Boolean = tokens(text).any { ':' in it && key(it) in BUCKETS }

    private fun last(text: String, key: String): String? {
        val token = tokens(text).lastOrNull { ':' in it && key(it) == key } ?: return null
        return value(token) ?: token.substringAfter(':').trim()
    }

    private val BUCKETS = setOf("bucket", "downsample")
    private val SUMMARIES = BUCKETS + setOf("stats", "rollup_stats")
}
