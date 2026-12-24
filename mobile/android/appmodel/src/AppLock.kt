package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.ApiException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

/** How long the app may be off the screen before it locks. */
enum class LockDelay(val seconds: Int) {
    AT_ONCE(0),
    ONE_MINUTE(60),
    FIVE_MINUTES(300),
    FIFTEEN_MINUTES(900),
}

/**
 * A time that no change of the date can move. [millis] also count while the device sleeps, and start
 * again with the device. [boot] is another one after each start.
 */
data class DeviceTime(val boot: String, val millis: Long)

/** The device asks for a face, a fingerprint or its passcode. */
fun interface DeviceAuthentication {
    enum class Answer { PASSED, REFUSED, NO_PASSCODE }

    suspend fun ask(question: LockQuestion): Answer
}

/** What the user is asked for, as the device shows it. */
enum class LockQuestion { UNLOCK, CHANGE }

enum class LockProblem { NO_PASSCODE, NOT_SAVED }

/**
 * Hides the app from others who hold the device. Off until the user switches it on.
 *
 * It is one setting for all installations, and [document] keeps it with the time until which the app
 * opens without asking. Whatever cannot be read or compared counts as locked. All calls and [scope]
 * use one thread.
 */
class AppLock(
    private val document: Document,
    private val scope: CoroutineScope,
    private val now: () -> DeviceTime,
    private val authentication: DeviceAuthentication,
) {
    enum class State {
        /** The setting is not read yet. */
        STARTING,
        OPEN,

        /** Off the screen. Whether it locks is decided when it comes back. */
        AWAY,
        LOCKED,
    }

    private val current = MutableStateFlow(State.STARTING)
    private val setting = MutableStateFlow<LockDelay?>(null)
    private val failure = MutableStateFlow<LockProblem?>(null)

    /** Set while the app is off the screen. */
    private var openUntil: DeviceTime? = null
    private var isOnScreen = false

    /** There is a setting that could not be read, so [delay] is not what the user chose. */
    private var isUnread = false
    private var isAsking = false
    private var hasAsked = false

    val state: StateFlow<State> = current.asStateFlow()

    /** Null while the lock is off. */
    val delay: StateFlow<LockDelay?> = setting.asStateFlow()

    /** Why the last [unlock] or [change] was not possible. */
    val problem: StateFlow<LockProblem?> = failure.asStateFlow()

    init {
        scope.launch {
            load()
            if (isOnScreen) returned()
        }
    }

    /** With a setting the first return decides: the system may start the app long before the user opens it. */
    private suspend fun load() {
        val saved =
            try {
                stored { document.read() }?.let(LockDocument::decode).also { isUnread = false }
            } catch (_: ApiException.StorageUnavailable) {
                isUnread = true
                LockDocument.UNREADABLE
            }
        setting.value = saved?.delay
        openUntil = saved?.openUntil
        current.value = if (saved == null) State.OPEN else State.AWAY
    }

    /**
     * Waits while the app is locked or off the screen. All work and every request of the app start with it. A
     * request that changes something may still be under way when the app locks.
     */
    suspend fun awaitOpen() {
        current.first { it == State.OPEN }
    }

    /**
     * Returns what [send] returns, and null when the app left the screen before that. [send] is cancelled then.
     *
     * The system can stop an app that is off the screen at any moment. What such an app has not sent yet would
     * go out when the user comes back, before the lock is open.
     */
    suspend fun <T : Any> whileOpen(send: suspend () -> T): T? = coroutineScope {
        var answer: T? = null
        val sending = launch { if (current.value == State.OPEN) answer = send() }
        val leaving =
            launch {
                current.first { it != State.OPEN }
                sending.cancel()
            }
        sending.join()
        leaving.cancel()
        answer
    }

    /**
     * The app has left the screen. A sign-in gets some minutes in the browser, so that it does not end
     * at a locked app.
     */
    fun left(isSigningIn: Boolean) {
        isOnScreen = false
        val delay = setting.value ?: return
        if (current.value != State.OPEN) return
        goAway(if (isSigningIn) maxOf(delay.seconds, SIGN_IN_SECONDS) else delay.seconds)
        saveTime()
    }

    private fun goAway(seconds: Int) {
        current.value = State.AWAY
        openUntil = now().let { it.copy(millis = it.millis + seconds * 1_000L) }
    }

    /** The app is on the screen, again or for the first time. */
    fun returned() {
        isOnScreen = true
        if (current.value == State.AWAY) decide()
    }

    private fun decide() {
        val (now, end) = now() to openUntil
        val isOpen = end != null && now.boot == end.boot && now.millis < end.millis
        hasAsked = false
        if (failure.value == LockProblem.NO_PASSCODE) failure.value = null
        if (isOpen) open() else current.value = State.LOCKED
    }

    /** An app that ends on the screen asks when it starts again. */
    private fun open() {
        current.value = State.OPEN
        if (openUntil == null) return
        openUntil = null
        saveTime()
    }

    /** The owner is here. The question may have covered the app, or the user left before its answer arrived. */
    private fun passed() {
        val delay = setting.value
        if (delay == null || isOnScreen) open() else goAway(maxOf(delay.seconds, PASSCODE_PAGE_SECONDS))
    }

    /** The locked screen is in front. Asks without a tap, but only once, as the user may say no. */
    fun shown() {
        if (hasAsked) return
        hasAsked = true
        unlock()
    }

    fun unlock() {
        if (current.value == State.LOCKED) ask(LockQuestion.UNLOCK) {}
    }

    /** Null switches the lock off. */
    fun change(delay: LockDelay?) {
        if (delay == setting.value) return
        ask(LockQuestion.CHANGE) {
            val before = setting.value
            setting.value = delay
            openUntil = null
            if (!save()) {
                setting.value = before
                failure.value = LockProblem.NOT_SAVED
            }
        }
    }

    /** After the last installation there is nothing to hide, and no screen left that has the setting. */
    internal suspend fun switchOff() {
        val before = setting.value ?: return
        setting.value = null
        if (save()) {
            openUntil = null
            current.value = State.OPEN
        } else {
            setting.value = before
        }
    }

    fun dismissProblem() {
        failure.value = null
    }

    private fun ask(question: LockQuestion, onPassed: suspend () -> Unit) {
        if (isAsking) return
        isAsking = true
        failure.value = null
        scope.launch {
            try {
                when (authentication.ask(question)) {
                    DeviceAuthentication.Answer.PASSED -> {
                        if (isUnread) load()
                        onPassed()
                        passed()
                    }

                    DeviceAuthentication.Answer.REFUSED -> Unit

                    DeviceAuthentication.Answer.NO_PASSCODE -> failure.value = LockProblem.NO_PASSCODE
                }
            } finally {
                isAsking = false
            }
        }
    }

    /** After a failure the time from before counts, which is at most that of one more leave. */
    private fun saveTime() {
        // It would replace the setting of the user.
        if (!isUnread) scope.launch { save() }
    }

    private suspend fun save(): Boolean = try {
        val delay = setting.value
        stored { if (delay == null) document.delete() else document.write(LockDocument(delay, openUntil).encode()) }
        isUnread = false
        true
    } catch (_: ApiException.StorageUnavailable) {
        false
    }

    private companion object {
        const val SIGN_IN_SECONDS = 300

        /** Enough for the page of the PIN to close, when it covered the app. */
        const val PASSCODE_PAGE_SECONDS = 5
    }
}
