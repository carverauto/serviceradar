package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.PagedState.Loading
import io.kotest.property.Arb
import io.kotest.property.arbitrary.choice
import io.kotest.property.arbitrary.int
import io.kotest.property.arbitrary.list
import io.kotest.property.arbitrary.long
import io.kotest.property.arbitrary.map
import io.kotest.property.arbitrary.of
import io.kotest.property.checkAll
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The list and the query call together, against a server that is slow and loses requests. */
class PagedListTest {
    private class Screen(test: TestScope, val server: FakeSrqlServer) {
        private val api = SrqlApi(test.signedInSession(server), Dispatchers.Unconfined)
        val list = PagedList<String, SrqlResult>(test.backgroundScope)
        val state
            get() = list.state.value
        val rows
            get() = state.pages.flatMap { it.rows }.map { (it.getValue("id") as Cell.Text).value }

        fun open(query: String) = list.open { cursor -> api.query(query, cursor) }
    }

    private sealed interface Step {
        data class Open(val rows: Int) : Step

        data class LoadMore(val times: Int) : Step

        data object Refresh : Step

        data object NextRequestFails : Step

        data class Wait(val millis: Long) : Step
    }

    private val steps =
        Arb.list(
            Arb.choice(
                Arb.int(0..30).map { Step.Open(it) },
                Arb.int(1..3).map { Step.LoadMore(it) },
                Arb.int(1..3).map { Step.LoadMore(it) },
                Arb.long(1L..300L).map { Step.Wait(it) },
                Arb.long(1L..300L).map { Step.Wait(it) },
                Arb.of(Step.Refresh, Step.NextRequestFails),
            ),
            1..40,
        )

    private val pageSizes = Arb.list(Arb.int(1..7), 1..5)
    private val delays = Arb.list(Arb.long(1L..200L), 1..5)

    @Test
    fun pagingNeverDropsOrRepeatsARow() {
        var longLists = 0
        var failures = 0
        runBlocking {
            checkAll(1_000, pageSizes, delays, steps) { sizes, delays, taken ->
                runTest {
                    val screen = Screen(this, FakeSrqlServer(sizes, delays))
                    var query = FakeSrqlServer.query(0, rows = 20)
                    screen.open(query)
                    taken.forEachIndexed { number, step ->
                        when (step) {
                            is Step.Open -> {
                                query = FakeSrqlServer.query(number + 1, step.rows)
                                screen.open(query)
                            }

                            is Step.LoadMore -> repeat(step.times) { screen.list.loadMore() }

                            Step.Refresh -> screen.list.refresh()

                            Step.NextRequestFails -> screen.server.failNext = true

                            is Step.Wait -> delay(step.millis)
                        }
                        // At any time the list is the start of the answer to the newest query.
                        assertEquals(FakeSrqlServer.rows(query).take(screen.rows.size), screen.rows)
                        if (screen.state.failure != null) failures++
                    }

                    screen.server.failNext = false
                    do {
                        // A failed refresh leaves a complete list with nothing more to load.
                        if (screen.state.failure != null) screen.list.retry() else screen.list.loadMore()
                        delay(1_000)
                    } while (screen.state.hasMore || screen.state.failure != null)
                    assertEquals(FakeSrqlServer.rows(query), screen.rows)
                    if (screen.state.pages.size > 2) longLists++
                }
            }
        }
        assertTrue("long lists: $longLists, failures: $failures", longLists > 0 && failures > 0)
    }

    @Test
    fun aFailedPageKeepsTheRowsAndIsAskedForAgain() = runTest {
        val screen = Screen(this, FakeSrqlServer(listOf(2), listOf(10L)))
        val query = FakeSrqlServer.query(1, rows = 4)
        screen.open(query)
        delay(20)
        screen.server.failNext = true
        screen.list.loadMore()
        delay(20)
        assertTrue(screen.state.failure is ApiException.Offline)
        assertNull(screen.state.loading)
        assertEquals(FakeSrqlServer.rows(query).take(2), screen.rows)

        screen.list.retry()
        assertNull(screen.state.failure)
        delay(20)
        assertEquals(FakeSrqlServer.rows(query), screen.rows)
        assertFalse(screen.state.hasMore)
        screen.list.loadMore()
        assertEquals(3, screen.server.requests)
    }

    @Test
    fun oneRequestAtATimeLoadsMore() = runTest {
        val screen = Screen(this, FakeSrqlServer(listOf(2), listOf(10L)))
        screen.open(FakeSrqlServer.query(1, rows = 6))
        repeat(3) {
            delay(2)
            screen.list.loadMore()
        }
        delay(20)
        repeat(3) {
            screen.list.loadMore()
            assertEquals(Loading.MORE, screen.state.loading)
            delay(2)
        }
        delay(20)
        assertEquals(2, screen.server.requests)
    }

    @Test
    fun aRefreshReplacesTheRowsOnlyWhenItsAnswerIsHere() = runTest {
        val screen = Screen(this, FakeSrqlServer(listOf(2), listOf(10L)))
        val query = FakeSrqlServer.query(1, rows = 4)
        screen.open(query)
        delay(20)
        screen.list.loadMore()
        delay(20)

        screen.server.failNext = true
        screen.list.refresh()
        assertEquals(4, screen.rows.size)
        delay(20)
        assertTrue(screen.state.failure is ApiException.Offline)
        assertEquals(4, screen.rows.size)

        // Asks for the first page again, not for the one after the last.
        screen.list.retry()
        // A second pull does not start over.
        screen.list.refresh()
        delay(20)
        assertEquals(FakeSrqlServer.rows(query).take(2), screen.rows)
        assertEquals(4, screen.server.requests)
    }

    @Test
    fun aChangeMadeWhileThePageAfterIsOnItsWayStays() = runTest {
        val screen = Screen(this, FakeSrqlServer(listOf(2), listOf(10L)))
        val query = FakeSrqlServer.query(1, rows = 4)
        screen.open(query)
        delay(20)
        screen.list.loadMore()
        screen.list.change { SrqlResult.decode("""{"results":["edited"]}""".toByteArray()) }
        delay(20)
        assertEquals(
            listOf("edited") + FakeSrqlServer.rows(query).drop(2),
            screen.state.pages.flatMap { page ->
                page.rows.flatMap { it.values }.map { (it as Cell.Text).value }
            },
        )
    }
}
