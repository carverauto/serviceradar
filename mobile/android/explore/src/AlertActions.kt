package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.ServerPath
import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.core.boolean
import com.serviceradar.mobile.core.parseObject
import com.serviceradar.mobile.dashboards.Answers
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.dashboards.srqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import java.time.Duration
import java.time.Instant
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

enum class SnoozeTime(val code: String, val label: String, val length: Duration) {
    QUARTER("15m", "15 minutes", Duration.ofMinutes(15)),
    HOUR("1h", "1 hour", Duration.ofHours(1)),
    FOUR_HOURS("4h", "4 hours", Duration.ofHours(4)),
    DAY("24h", "24 hours", Duration.ofHours(24)),
}

/** What a user can do with an alert. */
sealed class AlertAction(val kind: Kind) {
    /** The buttons. */
    enum class Kind(val label: String, internal val notDone: String) {
        ACKNOWLEDGE("Acknowledge", "Not acknowledged."),
        SNOOZE("Snooze", "Not snoozed."),
        UNSNOOZE("End snooze", "The snooze was not ended."),
        RESOLVE("Resolve", "Not resolved."),
    }

    data object Acknowledge : AlertAction(Kind.ACKNOWLEDGE)

    data class Snooze(val time: SnoozeTime) : AlertAction(Kind.SNOOZE)

    data object Unsnooze : AlertAction(Kind.UNSNOOZE)

    data object Resolve : AlertAction(Kind.RESOLVE)

    /**
     * What the user reads when the server did not answer the action with an alert. [installation] is its
     * name, and [reason] says why.
     */
    fun failure(error: ApiException, installation: String, reason: String): String = when (error) {
        is ApiException.Forbidden ->
            "Your account may not change alerts. Ask an administrator of $installation for access."

        is ApiException.NotFound -> reason

        is ApiException.Offline ->
            "${kind.notDone} $installation cannot be reached. The app does not send it later, so try again when " +
                "you are connected."

        else -> "${kind.notDone} $reason"
    }
}

/** The answer to an action: the alert as the server has it now, and whether the action changed it. */
data class AlertChange(val applied: Boolean, val alert: Alert) {
    /** What the user reads after [action]. */
    fun message(action: AlertAction, formats: Formats, now: Instant): String {
        if (!applied) return refusal(action, formats, now)
        return when (action) {
            AlertAction.Acknowledge -> "Acknowledged."

            // Not by the clock of the phone, which can be wrong.
            is AlertAction.Snooze ->
                alert.snoozeUntil?.let { "Snoozed until ${formats.moment(it, now)}." } ?: "Snoozed."

            AlertAction.Unsnooze -> "The snooze was ended."

            AlertAction.Resolve -> "Resolved."
        }
    }

    private fun refusal(action: AlertAction, formats: Formats, now: Instant): String {
        fun already(state: String) = "Already $state${alert.person(state, formats)?.let { " $it" }.orEmpty()}."
        return when (alert.status) {
            "acknowledged" -> already("acknowledged")

            "resolved" -> already("resolved")

            else ->
                if (action == AlertAction.Unsnooze) {
                    "The alert is not snoozed."
                } else {
                    "Nothing was changed. The alert is ${alert.statusWord(formats, now)}."
                }
        }
    }

    companion object {
        /** @throws ApiException.Unexpected when [body] is not the answer to an action. */
        fun decode(body: ByteArray): AlertChange {
            val document = parseObject(body)
            val applied = document?.boolean("applied")
            val alert = document?.get("alert") as? JsonObject
            if (applied == null || alert == null) throw ApiException.Unexpected(null)
            return AlertChange(applied, Alert(srqlRow(alert)))
        }
    }
}

/** Changes alerts. Nothing is kept for later: the user has to repeat a request that failed. */
class AlertsApi(private val session: Session, private val answers: Answers) {
    suspend fun change(id: String, action: AlertAction): AlertChange {
        // An ID from a row must not lead to another path.
        val place = if (WebPath.isId(id)) "/api/mobile/v1/alerts/$id/${action.kind.name.lowercase()}" else null
        val path = place?.let(ServerPath::parse) ?: throw ApiException.NotFound()
        val body = buildJsonObject { if (action is AlertAction.Snooze) put("duration", action.time.code) }
        return answers.read(AlertChange::decode) { session.post(path, body) }
    }
}
