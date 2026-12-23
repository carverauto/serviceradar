package com.serviceradar.mobile.ui.drawing

/** What the user can do about an alert. */
enum class AlertAnswer(val title: String) {
    ACKNOWLEDGE("Acknowledge"),
    SNOOZE("Snooze"),
    END_SNOOZE("End snooze"),
    RESOLVE("Resolve"),
}

/** Which buttons the bar below an alert has. The others are in its menu. */
enum class AlertStage(val answers: List<AlertAnswer>) {
    OPEN(listOf(AlertAnswer.ACKNOWLEDGE, AlertAnswer.SNOOZE)),
    ACKNOWLEDGED(listOf(AlertAnswer.RESOLVE)),
    SNOOZED(listOf(AlertAnswer.END_SNOOZE, AlertAnswer.RESOLVE)),
}

/** How a line in the list of alerts looks at its front. */
enum class AlertSign(val word: String) {
    CRITICAL("Critical"),
    WARNING("Warning"),
    INFO("Info"),
    SNOOZED("Snoozed"),
    RESOLVED("Resolved"),
}

/** "Acknowledging 3 alerts in 4 s". The server gets them when the time is up. */
fun undoText(alerts: Int, seconds: Int): String =
    "Acknowledging ${if (alerts == 1) "1 alert" else "$alerts alerts"} in $seconds s"
