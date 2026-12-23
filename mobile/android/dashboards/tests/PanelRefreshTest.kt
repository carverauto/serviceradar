package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.VirtualClock
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

/** Panels that load again by themselves while the user sees the dashboard. */
class PanelRefreshTest {
    private val asked = mutableListOf<String>()
    private var answerMillis = 10L
    private var failure: HttpResponse? = null

    private val server =
        HttpTransport { request ->
            val panel = request.url.substringAfter("/panels/").substringBefore("/")
            asked += panel
            delay(answerMillis)
            failure ?: ok(
                """{"panel_id":"$panel","type":"stat","generated_at":"2026-05-04T10:00:00Z","error":null,"data":null}""",
            )
        }

    /** A dashboard with one panel for each refresh time, named after it. */
    private fun TestScope.open(vararg seconds: Int): OpenDashboard {
        val panels = seconds.map {
            """{"id":"every-$it","title":"","type":"stat","layout":{},"refresh_seconds":$it}"""
        }
        val document =
            """{"id":"d-1","title":"","description":null,"favorite":false,"template":false,
                "web_path":"/dashboard/d-1","folder":null,"variables":[],"panels":$panels}"""
        val api = DashboardsApi(signedInSession(server), Dispatchers.Unconfined)
        return OpenDashboard(
            Dashboard.decode(document.toByteArray()),
            api,
            backgroundScope,
            VirtualClock(testScheduler),
        )
    }

    private fun taken(): Map<String, Int> = asked.groupingBy { it }.eachCount().also { asked.clear() }

    @Test
    fun eachPanelHasItsOwnTimeAndRestsWhileNobodyLooks() = runTest {
        val open = open(10, 25, 0)
        val look = launch { open.keepFresh() }
        delay(5)
        assertEquals(mapOf("every-10" to 1, "every-25" to 1, "every-0" to 1), taken())
        delay(50_000)
        assertEquals(mapOf("every-10" to 5, "every-25" to 2), taken())
        look.cancelAndJoin()
        delay(100_000)
        assertEquals(emptyMap<String, Int>(), taken())

        // What became due meanwhile is loaded at once, and one time.
        val again = launch { open.keepFresh() }
        delay(500)
        assertEquals(mapOf("every-10" to 1, "every-25" to 1), taken())
        again.cancelAndJoin()
    }

    @Test
    fun aBusyServerIsLeftAloneForAsLongAsItAsks() = runTest {
        val open = open(5)
        failure = HttpResponse(503, mapOf("Retry-After" to "60"), ByteArray(0))
        val look = launch { open.keepFresh() }
        delay(59_000)
        assertEquals(mapOf("every-5" to 1), taken())
        failure = null
        delay(2_500)
        assertEquals(mapOf("every-5" to 1), taken())
        look.cancelAndJoin()
    }

    @Test
    fun aServerSlowerThanTheRefreshTimeGetsAPause() = runTest {
        val open = open(5)
        answerMillis = 7_000
        val look = launch { open.keepFresh() }
        delay(60_500)
        // Answers come after 7 seconds, and the next request starts at the next multiple of 5.
        assertEquals(mapOf("every-5" to 7), taken())
        look.cancelAndJoin()
    }
}
