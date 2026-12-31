package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.Bootstrap
import com.serviceradar.mobile.core.IncompatibleInstallationException
import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.core.SignInStatus

/** The screen the app is on. */
sealed interface AppState {
    /** During sign-in, the displayed installation may differ from the active saved one. */
    val installation: Installation?
        get() = null

    data object Starting : AppState

    /** The user enters an address. [problem] says why the last [input] did not work. */
    data class Connect(val input: String = "", val problem: ConnectProblem? = null) : AppState

    data class Checking(val input: String, val address: InstallationAddress) : AppState

    data class SignIn(override val installation: Installation, val notice: SignInNotice? = null) : AppState

    data class SigningIn(override val installation: Installation) : AppState

    data class Loading(override val installation: Installation) : AppState

    data class Ready(
        override val installation: Installation,
        val bootstrap: Bootstrap,
        val session: Session,
        val screens: Screens,
    ) : AppState {
        val areas = Areas(bootstrap)
        val account = Account.of(bootstrap)
    }

    data class SigningOut(override val installation: Installation) : AppState

    data class Failed(val failure: Failure, val during: Step) : AppState {
        override val installation: Installation?
            get() = during.installation
    }

    /** What failed, and so what a retry repeats. */
    sealed interface Step {
        val installation: Installation?
            get() = null

        data object Start : Step

        data class Open(override val installation: Installation) : Step

        data class SignOut(override val installation: Installation) : Step
    }
}

/** Why the text in the address field did not lead to an installation. */
sealed interface ConnectProblem {
    data class NotAnAddress(val problem: InstallationAddress.Problem) : ConnectProblem

    data class CheckFailed(val address: InstallationAddress, val failure: Failure) : ConnectProblem
}

/** Why the user has to sign in. There is none when it is simply the next step. */
enum class SignInNotice {
    SESSION_ENDED,

    /** The installation did not accept the browser's answer, or it was not for this sign-in. */
    NOT_ACCEPTED,
    NO_BROWSER,
}

data class Failure(val problem: Problem, private val retryAfterSeconds: Long? = null) {
    /** How long the server asked the app to wait, rounded up. */
    val waitMinutes: Int?
        get() = retryAfterSeconds?.let { (it.coerceAtLeast(1) + SECONDS - 1) / SECONDS }?.toInt()

    companion object {
        private const val SECONDS = 60

        /** Returns null for a programming error. */
        internal fun of(e: Exception): Failure? =
            Problem.of(e)?.let { Failure(it, (e as? ApiException.ServerUnavailable)?.retryAfterSeconds) }
    }
}

enum class Problem {
    NOT_SERVICERADAR,
    APP_TOO_OLD,
    SERVER_TOO_OLD,

    /** An authenticating proxy in front of the installation blocks the app. */
    PASSIVE_PROXY,
    SIGN_IN_UNAVAILABLE,
    OFFLINE,
    UNTRUSTED_CERTIFICATE,
    SERVER_UNAVAILABLE,

    /** The installation knows the user but does not let them use the app. */
    NOT_ALLOWED,

    /** The phone could not read, store or delete something. */
    STORAGE_UNAVAILABLE,

    /** The list of saved installations is damaged, or a newer app wrote it. */
    SAVED_LIST_UNREADABLE,
    UNEXPECTED_ANSWER,
    ;

    companion object {
        internal fun of(e: Exception): Problem? = when (e) {
            is IncompatibleInstallationException -> when (e.problem) {
                IncompatibleInstallationException.Problem.NOT_SERVICERADAR -> NOT_SERVICERADAR
                IncompatibleInstallationException.Problem.APP_TOO_OLD -> APP_TOO_OLD
                IncompatibleInstallationException.Problem.SERVER_TOO_OLD -> SERVER_TOO_OLD
            }

            is SignInUnavailableException ->
                if (e.status == SignInStatus.PASSIVE_PROXY) PASSIVE_PROXY else SIGN_IN_UNAVAILABLE

            is UnreadableRegistryException -> SAVED_LIST_UNREADABLE

            is ApiException.Offline -> OFFLINE

            is ApiException.UntrustedCertificate -> UNTRUSTED_CERTIFICATE

            is ApiException.ServerUnavailable -> SERVER_UNAVAILABLE

            is ApiException.StorageUnavailable -> STORAGE_UNAVAILABLE

            is ApiException.Forbidden -> NOT_ALLOWED

            is ApiException -> UNEXPECTED_ANSWER

            else -> null
        }
    }
}
