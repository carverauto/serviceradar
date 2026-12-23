package com.serviceradar.mobile.explore

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.dashboards.needsStarRocks
import java.time.Clock
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** What one section of a screen shows. */
sealed interface PartState<out T> {
    data object Loading : PartState<Nothing>

    /** A [failure] is about a later request, which did not bring newer data. */
    data class Shown<T>(val value: T, val failure: ApiException? = null) : PartState<T>

    data object Empty : PartState<Nothing>

    data class Failed(val error: ApiException) : PartState<Nothing>
}

/** Why the last answer did not come, also when what was here before it stays. */
val PartState<*>.lastFailure: ApiException?
    get() = when (this) {
        is PartState.Failed -> error
        is PartState.Shown -> failure
        else -> null
    }

/**
 * A section that loads by itself, and only when the user gets to see it. [load] returns null when
 * there is nothing.
 *
 * Call it only from the thread that [scope] runs on.
 */
class Part<T : Any>(private val scope: CoroutineScope, private val clock: Clock, private val load: suspend () -> T?) {
    private val current = MutableStateFlow<PartState<T>>(PartState.Loading)
    private var request: Job? = null
    private var asked: Instant? = null
    private var pauseUntil = Instant.MIN

    val state: StateFlow<PartState<T>> = current.asStateFlow()

    /** Loads it the first time. */
    fun show() {
        if (asked == null) refresh()
    }

    /** Loads it again when it was shown and is a minute old, unless the server asked for a longer pause. */
    fun refreshIfDue() {
        val due = asked?.plus(REFRESH) ?: return
        if (clock.instant() >= maxOf(due, pauseUntil)) refresh()
    }

    /** Loads it again when it was shown. */
    fun refreshIfShown() {
        if (asked != null) refresh()
    }

    /** Loads it now. What is here stays until the answer comes. */
    fun refresh() {
        if (request?.isActive == true) return
        asked = clock.instant()
        if (current.value is PartState.Failed) current.value = PartState.Loading
        request =
            scope.launch {
                val answer = attempt { load() }
                // The answer can arrive although the request was cancelled.
                ensureActive()
                current.value = answer.fold({ if (it == null) PartState.Empty else PartState.Shown(it) }, ::failed)
            }
    }

    /** What is here belongs to another question now. Loads the new one when the part was shown. */
    fun restart() {
        cancel()
        current.value = PartState.Loading
        refreshIfShown()
    }

    /** Gives up a request that is under way. What is here stays. */
    fun cancel() {
        request?.cancel()
        request = null
    }

    /** Puts [value] in place of what is here, for example the answer to an action. */
    fun replace(value: T) {
        cancel()
        current.value = PartState.Shown(value)
    }

    fun change(edit: (T) -> T) {
        val shown = current.value as? PartState.Shown ?: return
        current.value = shown.copy(value = edit(shown.value))
    }

    private fun failed(e: Throwable): PartState<T> {
        val error = e as ApiException
        (error as? ApiException.ServerUnavailable)?.retryAfterSeconds?.let {
            pauseUntil = clock.instant().plusSeconds(it)
        }
        val shown = current.value as? PartState.Shown
        val isGone = error.needsStarRocks || error is ApiException.NotFound
        return if (shown == null || isGone) PartState.Failed(error) else shown.copy(failure = error)
    }
}

/** What the user looks at is asked for again after this time. */
val REFRESH: Duration = Duration.ofMinutes(1)

/** Calls [check] every second for as long as the caller waits. */
suspend fun everySecond(check: () -> Unit): Nothing {
    while (true) {
        check()
        delay(CHECK_MILLIS)
    }
}

private const val CHECK_MILLIS = 1_000L
