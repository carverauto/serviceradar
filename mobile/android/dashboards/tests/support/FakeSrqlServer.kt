package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.string
import java.io.IOException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/**
 * Answers the queries made by [query] in pages of [pageSizes] rows, each after one of [delays].
 * An answer also arrives when the app has given up on it.
 */
class FakeSrqlServer(private val pageSizes: List<Int>, private val delays: List<Long>) : HttpTransport {
    var failNext = false
    var requests = 0
        private set

    override suspend fun send(request: HttpRequest): HttpResponse {
        val fails = failNext
        failNext = false
        val wait = delays[requests++ % delays.size]
        return withContext(NonCancellable) {
            delay(wait)
            if (fails) throw IOException("request lost")
            answer(checkNotNull(request.json.string("query")), request.json.string("cursor"))
        }
    }

    private fun answer(query: String, cursor: String?): HttpResponse {
        check(cursor == null || cursor.startsWith("$query@")) { "$cursor is not for $query" }
        val rows = rows(query)
        val start = cursor?.substringAfterLast("@")?.toInt() ?: 0
        val end = minOf(rows.size, start + pageSizes[start % pageSizes.size])
        val next = if (end < rows.size) "\"$query@$end\"" else "null"
        val results = rows.subList(start, end).joinToString { "\"$it\"" }
        return ok("""{"results":[$results],"pagination":{"next_cursor":$next},"schema":{"columns":["id"]}}""")
    }

    companion object {
        fun query(number: Int, rows: Int) = "in:list_$number rows:$rows"

        /** Every row of an answer names its query. */
        fun rows(query: String): List<String> = List(query.substringAfterLast(":").toInt()) { "$query#$it" }
    }
}
