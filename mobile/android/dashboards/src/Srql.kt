package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.ServerPath
import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.core.string
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/** A row by column name. It can hold fields that are not in [SrqlResult.columns], such as aliases. */
typealias SrqlRow = Map<String, Cell>

/** One page of an SRQL answer. */
class SrqlResult private constructor(
    /** The names in the order the server gives them, or sorted when it gives none. */
    val columns: List<String>,
    val rows: List<SrqlRow>,
    override val next: String?,
    /** Text the user must see with the rows, for example that vulnerability data is out of date. */
    val notice: String?,
) : ResultPage<String> {
    /** The page after the user changed something that is on it. */
    fun mapRows(change: (SrqlRow) -> SrqlRow) = SrqlResult(columns, rows.map(change), next, notice)

    /** The page with its rows in another order. */
    fun ordered(order: (List<SrqlRow>) -> List<SrqlRow>) = SrqlResult(columns, order(rows), next, notice)

    /** The page as the last one, for a query that says itself how many rows it wants. */
    fun asLastPage() = SrqlResult(columns, rows, next = null, notice)

    companion object {
        /** The column of an answer that names none and has bare values as rows. */
        private const val VALUE_COLUMN = "value"

        /** @throws ApiException.Unexpected when [body] is not an SRQL answer. */
        fun decode(body: ByteArray): SrqlResult = decodeDocument(body) { document ->
            val results = document.array("results")
            // The entities that are not read from a database have no schema.
            val schema = (document["schema"] as? JsonObject)?.let(::columnNames).orEmpty()
            val rows = results.decodeEach { row(it, schema) }
            SrqlResult(
                columns = schema.ifEmpty { rows.flatMapTo(sortedSetOf()) { it.keys }.toList() },
                rows = rows,
                next = (document["pagination"] as? JsonObject)?.string("next_cursor")?.ifEmpty { null },
                notice = document.string("notice"),
            )
        }

        private fun columnNames(schema: JsonObject): List<String> = (schema["columns"] as? JsonArray).orEmpty()
            .decodeEach(::plainText).distinct()

        /** The server sends the rows of a one-column query as bare values, except from the warehouse. */
        private fun row(element: JsonElement, schema: List<String>): SrqlRow {
            val only = if (schema.isEmpty()) VALUE_COLUMN else schema.singleOrNull()
            return when {
                element is JsonObject && (schema.size != 1 || only in element) ->
                    srqlRow(element)

                only != null -> mapOf(only to Cell.of(element))

                else -> malformed()
            }
        }
    }
}

/** The installation has no store for the data. What it sent before is out of date, so nobody should see it. */
val ApiException.needsStarRocks: Boolean
    get() = (this as? ApiException.Rejected)?.reason == "starrocks_required"

/** The fields of [element] as a row, for answers that hold one outside a query. */
fun srqlRow(element: JsonObject): SrqlRow = element.mapValues { Cell.of(it.value) }

/** Runs SRQL queries on the installation, with the same rules as [DashboardsApi]. */
class SrqlApi(
    private val session: Session,
    decoding: CoroutineDispatcher = Dispatchers.Default,
    onSessionEnded: () -> Unit = {},
) {
    private val answers = Answers(decoding, onSessionEnded)

    /**
     * Returns the page of [query] that starts at [cursor], or the first page.
     *
     * @throws ApiException.Rejected when the server cannot run the query. The reason is
     *   "starrocks_required" when the installation has no store for this data.
     */
    suspend fun query(query: String, cursor: String? = null, limit: Int = PAGE_SIZE): SrqlResult {
        val request =
            buildJsonObject {
                put("query", query)
                put("limit", limit)
                put("cursor", cursor)
            }
        return answers.read(SrqlResult::decode) { session.post(PATH, request) }
    }

    private companion object {
        val PATH: ServerPath = checkNotNull(ServerPath.parse("/api/query"))
        const val PAGE_SIZE = 100
    }
}
