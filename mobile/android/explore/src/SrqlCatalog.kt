package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.ServerPath
import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.core.parseObject
import com.serviceradar.mobile.dashboards.Answers
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** The words of the query language that the editor offers. */
class SrqlCatalog internal constructor(private val entities: Map<String, Entity>, private val controls: List<String>) {
    /** [fields] can be filtered. [values] has the words that some of them take. */
    internal class Entity(val fields: List<String>, val values: Map<String, List<String>>)

    /** Puts [word] in place of the letters from [start] to the cursor. */
    data class Suggestion(val word: String, private val start: Int, private val cursor: Int) {
        fun appliedTo(text: String): String = text.replaceRange(start, cursor, word)

        val cursorAfter: Int
            get() = start + word.length
    }

    /** What the word that ends at [cursor] can become. */
    fun suggestions(text: String, cursor: Int): List<Suggestion> {
        val start = text.take(cursor).indexOfLast { it.isWhitespace() } + 1
        val typed = text.substring(start, cursor)
        val field = typed.substringBefore(':', "")
        val words = when {
            typed.isEmpty() -> emptyList()
            field.equals("in", ignoreCase = true) -> entities.keys.map { "in:$it" }
            field.isNotEmpty() -> entity(text)?.values?.get(field).orEmpty().map { "$field:$it" }
            else -> entity(text)?.fields.orEmpty().map { "$it:" } + controls + "in:"
        }
        return words.distinct().filter { it.startsWith(typed, ignoreCase = true) && it != typed }
            .sorted().take(MAX_SUGGESTIONS).map { Suggestion(it, start, cursor) }
    }

    private fun entity(text: String) = SrqlText.entity(text)?.let(entities::get)

    companion object {
        private const val MAX_SUGGESTIONS = 8
        private val PATH = checkNotNull(ServerPath.parse("/api/srql/catalog"))

        suspend fun load(session: Session, answers: Answers): SrqlCatalog = answers.read(::decode) { session.get(PATH) }

        /** @throws ApiException.Unexpected when [body] is not a catalog. */
        fun decode(body: ByteArray): SrqlCatalog {
            val document = parseObject(body)
            val entities = document?.get("entities") as? JsonObject ?: throw ApiException.Unexpected(null)
            return SrqlCatalog(entities.mapValues { entity(it.value) }, words(document["control_tokens"]))
        }

        private fun entity(element: JsonElement): Entity {
            val entity = element as? JsonObject
            val fields = entity?.get("fields") as? JsonObject
            val values = entity?.get("enums") as? JsonObject
            return Entity(words(fields?.get("filter")), values.orEmpty().mapValues { words(it.value) })
        }

        private fun words(element: JsonElement?): List<String> =
            (element as? JsonArray).orEmpty().mapNotNull { (it as? JsonPrimitive)?.takeIf(JsonPrimitive::isString) }
                .map { it.content }
    }
}
