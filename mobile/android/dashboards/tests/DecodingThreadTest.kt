package com.serviceradar.mobile.dashboards

import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Runnable
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

/** The app calls from its main thread, and an answer can have megabytes. */
class DecodingThreadTest {
    /** Counts what the calls hand over, and runs it at once. */
    private class Background : CoroutineDispatcher() {
        var blocks = 0

        override fun dispatch(context: CoroutineContext, block: Runnable) {
            blocks++
            block.run()
        }
    }

    @Test
    fun noAnswerIsReadOnTheThreadOfTheCaller() = runTest {
        val background = Background()
        var answer = ""
        val session = signedInSession { ok(Documents.read(answer)) }
        val dashboards = DashboardsApi(session, background)
        val srql = SrqlApi(session, background)
        val authored = Dashboard.decode(Documents.read("dashboard"))
        val calls =
            mapOf<String, suspend () -> Any>(
                "dashboards_folder" to { dashboards.folder("f-1") },
                "dashboards_search" to { dashboards.search("hall") },
                "dashboard" to { dashboards.dashboard("d-1", null) },
                "panel_table" to { dashboards.panel(authored, "p-1", PanelInputs(null, emptyMap(), null)) },
                "srql_rows" to { srql.query("in:devices") },
            )
        for ((document, call) in calls) {
            answer = document
            background.blocks = 0
            call()
            assertEquals(document, 1, background.blocks)
        }
    }
}
