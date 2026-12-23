package com.serviceradar.mobile.explore

import com.serviceradar.mobile.explore.state.AlertAround
import com.serviceradar.mobile.explore.state.StateQueries
import java.io.File
import java.time.Duration
import java.time.Instant
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Test

class StateQueriesTest {
    private fun axis(raised: Instant, resolved: Instant? = null) = checkNotNull(
        AlertAround.axis(
            Alert(
                row(
                    """{"status":"${if (resolved == null) "pending" else "resolved"}","triggered_at":"$raised",
                "resolved_at":${resolved?.let { "\"$it\"" }}}""",
                ),
            ),
            NOW,
        ),
    )

    /** The server parses and runs each of these texts in its own tests. */
    @Test
    fun theAppWritesTheQueriesOfTheContract() {
        val file = File(checkNotNull(System.getenv("QUERIES"))).resolveSibling("state_queries.json")
        val contract = Json.parseToJsonElement(file.readText()).jsonArray.map { it.jsonObject }
            .associate { it.getValue("id").jsonPrimitive.content to it.getValue("text").jsonPrimitive.content }
        val devices = listOf("sr:00000000-0000-4000-8000-0000000000d1", "sr:00000000-0000-4000-8000-0000000000d2")
        val sites = listOf("SITE01", "SITE \"B\"")
        val outage = axis(Instant.parse("2026-06-12T11:43:20Z"))
        val disk = axis(Instant.parse("2026-06-12T07:45:00Z"))
        val queries = with(StateQueries) {
            mapOf(
                "home_devices" to this.devices,
                "home_devices_by_type" to devicesByType,
                "home_alerts" to openAlerts,
                "home_last_hours" to lastAlerts,
                "home_offline_by_site" to offlineBySite,
                "home_devices_of_alerts" to devicesOf(devices),
                "home_offline_devices" to offlineDevices(emptyList()),
                "home_offline_devices_of_sites" to offlineDevices(sites),
                "home_offline_by_type" to offlineByType(emptyList()),
                "home_offline_by_type_of_site" to offlineByType(listOf("SITE01")),
                "home_devices_by_site" to devicesBySite(sites),
                "alerts_by_severity" to openBySeverity,
                "alerts_resolved_count" to resolvedCount,
                "alert_reply_time" to replyTime(devices[0], outage),
                "alert_metric" to metric(devices[0], "cpu.usage_percent", disk),
                "alert_site" to site("SITE01"),
                "alert_other_alerts" to alertsOf(devices),
                "alert_logs" to logs(devices, outage),
            )
        }
        assertEquals(contract, queries.mapValues { it.value.text })
    }

    @Test
    fun aLongerTimeHasWiderSteps() {
        val steps = listOf(3L to 1L, 12L to 5L, 48L to 15L, 336L to 60L, 3_000L to 360L)
        for ((hours, minutes) in steps) {
            val axis = axis(NOW - Duration.ofHours(hours) + Duration.ofMinutes(30))
            assertEquals("$hours hours", Duration.ofMinutes(minutes), axis.bucket)
        }
    }

    @Test
    fun theTimeOfAResolvedAlertEndsShortlyAfterIt() {
        val axis = axis(NOW - Duration.ofHours(2), resolved = NOW - Duration.ofHours(1))
        assertEquals(NOW - Duration.ofMinutes(150) to NOW - Duration.ofMinutes(45), axis.start to axis.end)
    }
}
