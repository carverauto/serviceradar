package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.HttpRequest
import com.serviceradar.mobile.core.HttpResponse
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.dashboards.Answers
import com.serviceradar.mobile.dashboards.json
import com.serviceradar.mobile.dashboards.ok
import com.serviceradar.mobile.dashboards.signedInSession
import java.io.IOException
import java.time.Instant
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/** An action ends in one request and one sentence. */
@OptIn(ExperimentalCoroutinesApi::class)
class AlertTest {
    private val requests = mutableListOf<HttpRequest>()
    private var answer: () -> HttpResponse = { ok("""{"applied":true,"alert":{"id":"a-1","status":"resolved"}}""") }

    private fun TestScope.api() = AlertsApi(
        signedInSession(object : HttpTransport {
            override suspend fun send(request: HttpRequest): HttpResponse {
                requests += request
                return answer()
            }
        }),
        Answers(Dispatchers.Unconfined),
    )

    private fun change(applied: Boolean, alert: String) =
        AlertChange.decode("""{"applied":$applied,"alert":{"id":"a-1",$alert}}""".toByteArray())

    private suspend fun failure(call: suspend () -> Any): ApiException =
        checkNotNull(runCatching { call() }.exceptionOrNull() as? ApiException)

    @Test
    fun eachActionHasItsPlaceAndBody() = runTest {
        val api = api()
        api.change("a-1", AlertAction.Acknowledge)
        api.change("a-1", AlertAction.Snooze(SnoozeTime.FOUR_HOURS))
        api.change("a-1", AlertAction.Unsnooze)
        api.change("a-1", AlertAction.Resolve)
        assertEquals(
            listOf("acknowledge {}", """snooze {"duration":"4h"}""", "unsnooze {}", "resolve {}"),
            requests.map { "${it.url.substringAfter("/api/mobile/v1/alerts/a-1/")} ${it.json}" },
        )
    }

    @Test
    fun aLostRequestIsNotRepeated() = runTest {
        answer = { throw IOException("lost") }
        assertTrue(failure { api().change("a-1", AlertAction.Resolve) } is ApiException.Offline)
        testScheduler.advanceTimeBy(3_600_000)
        assertEquals(1, requests.size)
    }

    @Test
    fun anIdCannotLeadToAnotherAction() = runTest {
        for (id in listOf("", "..", "a/resolve", "a?b", "a%2Fb")) {
            assertTrue(id, failure { api().change(id, AlertAction.Acknowledge) } is ApiException.NotFound)
        }
        assertEquals(0, requests.size)
    }

    @Test
    fun theAnswerSaysWhatHappened() {
        fun message(action: AlertAction, change: AlertChange) = change.message(action, FORMATS, NOW)
        val until = "2026-06-12T13:00:00Z"
        val time = FORMATS.time(Instant.parse(until))
        val date = FORMATS.dateTime(until)
        val snoozed = change(true, """"status":"pending","snooze_until":"$until"""")
        val hour = AlertAction.Snooze(SnoozeTime.HOUR)
        assertEquals("Snoozed until $time.", message(hour, snoozed))
        // The clock of the phone can be wrong.
        val late = snoozed.message(hour, FORMATS, NOW.plusSeconds(86_400))
        assertTrue(late, late.startsWith("Snoozed until ") && late.endsWith("$time."))
        assertEquals("Snoozed.", message(hour, change(true, """"status":"pending"""")))
        val byOther =
            """"status":"acknowledged","acknowledged_by":"other.operator@example.com","acknowledged_at":"$until""""
        assertEquals(
            "Already acknowledged by other.operator@example.com, $date.",
            message(AlertAction.Acknowledge, change(false, byOther)),
        )
        assertEquals("Already resolved.", message(hour, change(false, """"status":"resolved"""")))
        val open = change(false, """"status":"pending"""")
        assertEquals("The alert is not snoozed.", message(AlertAction.Unsnooze, open))
        assertEquals("Nothing was changed. The alert is Pending.", message(hour, open))
    }

    @Test
    fun aFailureSaysWhatWasNotDone() {
        fun text(error: ApiException) = AlertAction.Resolve.failure(error, "SITE01", "It is broken.")
        assertEquals("Not resolved. It is broken.", text(ApiException.Unexpected(null)))
        assertEquals("It is broken.", text(ApiException.NotFound()))
        assertTrue(text(ApiException.Forbidden()).startsWith("Your account may not change alerts."))
        assertTrue("does not send it later" in text(ApiException.Offline(IOException())))
    }

    @Test
    fun onlyActionsThatCanWorkAreOffered() {
        fun actions(json: String) = Alert(row(json)).actions(NOW).map { it.label }
        assertEquals(listOf("Acknowledge", "Snooze", "Resolve"), actions("""{"status":"pending"}"""))
        assertEquals(
            listOf("End snooze", "Resolve", "Acknowledge", "Snooze"),
            actions("""{"status":"escalated","snooze_until":"2026-06-12T12:00:01Z"}"""),
        )
        assertEquals(listOf("Resolve"), actions("""{"status":"acknowledged"}"""))
        assertEquals(emptyList<String>(), actions("""{"status":"suppressed"}""") + actions("{}"))
    }

    @Test
    fun anAnswerWithoutAnAlertIsNotAChange() {
        for (body in listOf("", "{}", """{"applied":true}""", """{"applied":"yes","alert":{}}""")) {
            assertThrows(body, ApiException.Unexpected::class.java) { AlertChange.decode(body.toByteArray()) }
        }
    }
}
