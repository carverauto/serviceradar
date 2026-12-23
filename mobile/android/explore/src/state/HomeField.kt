package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.RowsView
import java.time.Instant

/** A button of the state field. */
sealed class HomeButton(val title: String) {
    /** [hasMore] when the server has more of them than the app, and [isOneOfSeveral] when others are open too. */
    data class Acknowledge(
        val alerts: List<Alert>,
        val hasMore: Boolean = false,
        private val isOneOfSeveral: Boolean = false,
    ) : HomeButton(
        when {
            hasMore -> "Acknowledge these ${alerts.size}"
            isOneOfSeveral -> "Acknowledge 1 alert"
            alerts.size == 1 -> "Acknowledge"
            else -> "Acknowledge all ${alerts.size}"
        },
    )

    data class Open(val alert: Alert) : HomeButton("Open")

    data class OpenDevice(val device: StateDevice) : HomeButton("Open")

    data class Resolve(val alert: Alert) : HomeButton("Resolve")

    data object OpenAlerts : HomeButton("Open alerts")

    /** [CheckAgain] and this one do the same. Only here something went wrong. */
    data object TryAgain : HomeButton("Try again")

    data object CheckAgain : HomeButton("Check again")
}

/** The sentence at the top of Home. */
data class HomeField(
    val situation: Situation,
    val title: String? = null,
    val detail: String? = null,
    val buttons: List<HomeButton> = emptyList(),
) {
    enum class Situation {
        CRITICAL,

        /** Critical, but somebody has it. */
        ACKNOWLEDGED,
        FAULT,
        CALM,

        /** Nothing is known to be broken, but not all is known. */
        UNKNOWN,

        /** The last state that is known. It is never red or green. */
        OLD,
        LOADING,
        EMPTY,

        /** The user sees neither devices nor alerts. */
        CAMERAS,
    }

    companion object {
        /**
         * [address] is where the first devices are added, and [cameras] are for a user who sees nothing else. The iOS
         * app says the same.
         */
        fun of(
            state: InstallationState,
            address: String,
            formats: Formats,
            now: Instant,
            cameras: RowsView? = null,
        ): HomeField {
            val access = state.access
            val home = state.home
            return when {
                !access.hasDevices && !access.hasAlerts ->
                    HomeField(Situation.CAMERAS, cameras?.let(::camerasTitle))

                home == null -> when (state.failure) {
                    null -> HomeField(Situation.LOADING)
                    else -> HomeField(Situation.OLD, lost(state.failure), buttons = listOf(HomeButton.TryAgain))
                }

                state.isHomeOld(now) -> old(state, home, formats, now)

                home.devices?.total == 0 && state.open?.alerts.orEmpty().isEmpty() -> HomeField(
                    Situation.EMPTY,
                    "No devices yet",
                    "Open $address on a computer to add the first ones.",
                    listOf(HomeButton.CheckAgain),
                )

                else -> StateSentence(state, home, formats, now).field()
            }
        }

        private fun lost(failure: ApiException) = if (failure is ApiException.Offline) "No connection" else "No answer"

        private fun old(state: InstallationState, home: HomeRound, formats: Formats, now: Instant): HomeField {
            val time = formats.point(home.at, now)
            val answered = formats.point(state.answeredAt ?: home.at, now)
            // As it was then, also for what is counted from now.
            val past = StateSentence(state, home, formats, home.at).past()
            val failure = state.failure
            return if (failure == null) {
                HomeField(Situation.OLD, past, "At $time. Checking the state now.")
            } else {
                // The app can have asked for less in the meantime.
                val detail = if (answered == time) "$past." else "At $time: $past."
                HomeField(Situation.OLD, "${lost(failure)} since $answered", detail, listOf(HomeButton.TryAgain))
            }
        }
    }
}
