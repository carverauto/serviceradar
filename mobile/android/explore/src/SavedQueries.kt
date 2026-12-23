package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.parseObject
import com.serviceradar.mobile.core.string
import java.time.Instant
import java.util.UUID
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.addJsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject

/** A query that the user keeps on this device. */
data class SavedQuery(val id: UUID, val name: String, val text: String, val created: Instant)

/** The file exists but cannot be understood. It is left as it is. */
class UnreadableQueriesException(cause: Exception) : Exception("unreadable saved queries", cause)

/** The saved queries of every user of one installation. The newest of a user is the first. */
data class SavedQueries(private val byUser: Map<String, List<SavedQuery>> = emptyMap()) {
    fun of(user: String): List<SavedQuery> = byUser[user].orEmpty()

    fun named(user: String, name: String): SavedQuery? = of(user).find { it.name == name }

    /** Whether there is room for a query with this [name]. One that is there is replaced. */
    fun hasRoom(user: String, name: String): Boolean = named(user, name) != null || of(user).size < MAX_QUERIES

    /** Takes the place of the query with the same name. Changes nothing without room. */
    fun add(user: String, query: SavedQuery): SavedQueries =
        if (hasRoom(user, query.name)) with(user, listOf(query) + of(user).filter { it.name != query.name }) else this

    /** Changes nothing when another query has the [name]. */
    fun rename(user: String, id: UUID, name: String): SavedQueries = if (named(user, name) != null) {
        this
    } else {
        with(user, of(user).map { if (it.id == id) it.copy(name = name) else it })
    }

    fun remove(user: String, id: UUID): SavedQueries = with(user, of(user).filter { it.id != id })

    private fun with(user: String, queries: List<SavedQuery>) = SavedQueries(byUser + (user to queries))

    fun encode(): ByteArray = buildJsonObject {
        put("version", VERSION)
        putJsonObject("users") {
            for ((user, queries) in byUser) {
                putJsonArray(user) {
                    for (query in queries) {
                        addJsonObject {
                            put("id", query.id.toString())
                            put("name", query.name)
                            put("text", query.text)
                            put("created", query.created.toString())
                        }
                    }
                }
            }
        }
    }.toString().toByteArray()

    companion object {
        const val MAX_QUERIES = 100
        private const val MAX_NAME = 80
        private const val VERSION = 1

        /** The name as it is stored, or null when it is empty or too long. */
        fun name(typed: String): String? = typed.trim().takeIf { it.codePointCount(0, it.length) in 1..MAX_NAME }

        /** @throws UnreadableQueriesException also when only one query is damaged. */
        fun decode(bytes: ByteArray): SavedQueries = try {
            val document = requireNotNull(parseObject(bytes)) { "not an object" }
            require(document["version"] == JsonPrimitive(VERSION)) { "version ${document["version"]}" }
            val users = document.getValue("users") as JsonObject
            SavedQueries(users.mapValues { (_, queries) -> (queries as JsonArray).map { query(it as JsonObject) } })
        } catch (e: RuntimeException) {
            throw UnreadableQueriesException(e)
        }

        private fun query(fields: JsonObject): SavedQuery {
            fun text(name: String) = requireNotNull(fields.string(name)) { "no $name" }
            return SavedQuery(UUID.fromString(text("id")), text("name"), text("text"), Instant.parse(text("created")))
        }
    }
}
