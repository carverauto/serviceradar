package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.VirtualClock
import com.serviceradar.mobile.dashboards.SrqlApi
import com.serviceradar.mobile.dashboards.json
import com.serviceradar.mobile.dashboards.ok
import com.serviceradar.mobile.dashboards.signedInSession
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** How often a list asks the server while the user looks at it. */
@OptIn(ExperimentalCoroutinesApi::class)
class RowListTest {
    private val requests = mutableListOf<HttpRequest>()
    private var answer = ok(answer(listOf("""{"id":"1"}"""), next = "cursor-1"))

    private fun TestScope.list() = RowList(
        SrqlApi(
            signedInSession(object : HttpTransport {
                override suspend fun send(request: HttpRequest): HttpResponse {
                    requests += request
                    return answer
                }
            }),
            Dispatchers.Unconfined,
        ),
        backgroundScope,
        VirtualClock(testScheduler),
    )

    /** The user looks at the list for so many [seconds]. */
    private fun TestScope.look(list: RowList, seconds: Int) {
        val visible = launch { everySecond(list::refreshIfDue) }
        testScheduler.advanceTimeBy(seconds * 1_000L)
        visible.cancel()
    }

    @Test
    fun refreshesEveryMinuteUntilTheUserScrollsOn() = runTest {
        val list = list()
        list.open("in:logs", pageSize = 50)
        look(list, 185)
        assertEquals("the first page and three refreshes", 4, requests.size)
        list.loadMore()
        look(list, 300)
        assertEquals("a refresh would take the user's place away", 5, requests.size)
        assertEquals(2, list.state.value.pages.size)
    }

    @Test
    fun aFailedRefreshWaitsAsLongAsTheServerAsks() = runTest {
        val list = list()
        list.open("in:logs", pageSize = 50)
        look(list, 30)
        answer = HttpResponse(429, mapOf("Retry-After" to "200"), ByteArray(0))
        look(list, 40)
        assertEquals(2, requests.size)
        assertEquals("the rows stay", 1, list.state.value.pages.size)
        look(list, 150)
        assertEquals(2, requests.size)
        look(list, 60)
        assertEquals(3, requests.size)
    }

    @Test
    fun aQueryWithItsOwnLimitIsOnePage() = runTest {
        val list = list()
        for ((query, limit) in listOf("in:logs limit:20" to 20, "in:logs limit:9000" to 500, "in:logs" to 50)) {
            list.open(query, pageSize = 50)
            testScheduler.runCurrent()
            assertEquals(query, JsonPrimitive(limit), requests.last().json["limit"])
            // The server would count the limit again from the start of each page.
            assertEquals(query, "limit" !in query, list.state.value.hasMore)
        }
    }

    /** The phone keeps all rows of a list, so there is an end to it. */
    @Test
    fun aListEndsAtTenThousandRows() = runTest {
        answer = ok(answer(List(5_000) { """{"id":"$it"}""" }, next = "cursor-1"))
        val list = list()
        list.open("in:logs", pageSize = 50)
        testScheduler.runCurrent()
        assertTrue(list.state.value.hasMore)
        list.loadMore()
        testScheduler.runCurrent()
        assertEquals(2, list.state.value.pages.size)
        assertFalse(list.state.value.hasMore)
        assertEquals("Showing the first 10,000 rows.", RowList.note("in:logs", list.state.value.pages))
        list.refresh()
        testScheduler.runCurrent()
        assertTrue("a refresh starts again", list.state.value.hasMore)
    }

    @Test
    fun saysWhatToDoAboutAFailure() = runTest {
        val list = list()
        fun view() = RowsView.of(list.state.value, "No logs match.", { "$it" }) { row, at ->
            ExploreList.LOGS.row(row, FORMATS, at)
        }
        list.open("in:logs", pageSize = 50)
        assertTrue(view().isLoading)
        answer = HttpResponse(400, emptyMap(), """{"error":"unknown field colour"}""".toByteArray())
        testScheduler.runCurrent()
        list.open("in:logs colour:red", pageSize = 50)
        testScheduler.runCurrent()
        assertTrue("the user has to change the query", view().isRefused)
        assertTrue("a query that took too long can work the next time", view().canRetry)
        answer = ok(answer(emptyList()))
        list.open("in:logs", pageSize = 50)
        testScheduler.runCurrent()
        assertEquals("No logs match.", view().empty)
        answer = HttpResponse(400, emptyMap(), """{"error":"starrocks_required"}""".toByteArray())
        list.refresh()
        testScheduler.runCurrent()
        assertFalse("nothing is wrong with the query", view().isRefused)
        assertTrue(view().canRetry)
    }
}
