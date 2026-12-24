package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.explore.REFRESH
import java.time.Clock
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/**
 * What the first screen of a tab asks for together. [ask] returns why it got no answer.
 *
 * Call it only from the thread that [scope] runs on.
 */
internal class Rounds(
    private val scope: CoroutineScope,
    private val clock: Clock,
    private val ask: suspend () -> ApiException?,
) {
    private val asking = MutableStateFlow(false)
    private var round: Job? = null
    private var due = Instant.MAX

    /** Whether an answer is under way. */
    val isAsking: StateFlow<Boolean> = asking.asStateFlow()

    /** The round began because it was time, and the user has not asked for it since. */
    var isAutomatic = false
        private set

    /** Asks now. A round that is under way goes on. */
    fun refresh() {
        isAutomatic = false
        if (!asking.value) begin()
    }

    /** Asks for something else than the round that is under way. */
    fun start() {
        isAutomatic = false
        begin()
    }

    private fun begin() {
        round?.cancel()
        due = clock.instant() + REFRESH
        asking.value = true
        round = scope.launch {
            val failure = ask()
            (failure as? ApiException.ServerUnavailable)?.retryAfterSeconds?.let {
                due = maxOf(due, clock.instant().plusSeconds(it))
            }
            asking.value = false
        }
    }

    /** Asks again a minute after the last round. */
    fun refreshIfDue() {
        if (clock.instant() < due || asking.value) return
        isAutomatic = true
        begin()
    }

    fun stop() {
        round?.cancel()
        due = Instant.MAX
        asking.value = false
    }
}
