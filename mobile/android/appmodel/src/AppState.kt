package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.Bootstrap
import com.serviceradar.mobile.core.IncompatibleInstallationException
import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.core.SignInStatus

/** The screen the app is on. */
sealed interface AppState {
    /** The saved installation this screen is about. */
    val installation: Installation?
        get() = null

    data object Starting : AppState

    /** The user enters an address. [problem] says why the last [input] is not one. */
    data class Connect(val input: String = "", val problem: InstallationAddress.Problem? = null) : AppState

    data class Checking(val address: InstallationAddress) : AppState

    data class SignIn(override val installation: Installation, val notice: SignInNotice? = null) : AppState

    data class SigningIn(override val installation: Installation) : AppState

    data class Loading(override val installation: Installation) : AppState

    data class Ready(override val installation: Installation, val bootstrap: Bootstrap, val session: Session) :
        AppState {
        val areas = Areas(bootstrap)
        val account = Account.of(bootstrap)
    }

    data class SigningOut(override val installation: Installation) : AppState

    data class Failed(val problem: Problem, val during: Step, private val retryAfterSeconds: Long? = null) : AppState {
        /** How long the server asked the app to wait, rounded up. */
        val waitMinutes: Int?
            get() = retryAfterSeconds?.let { (it.coerceAtLeast(1) + SECONDS - 1) / SECONDS }?.toInt()

        override val installation: Installation?
            get() = during.installation

        private companion object {
            const val SECONDS = 60
        }
    }

    /** What failed, and so what a retry repeats. */
    sealed interface Step {
        val installation: Installation?
            get() = null

        data object Start : Step

        data class Check(val address: InstallationAddress) : Step

        data class Open(override val installation: Installation) : Step

        data class SignOut(override val installation: Installation) : Step
    }
}

/** Why the user has to sign in. There is none when it is simply the next step. */
enum class SignInNotice {
    SESSION_ENDED,

    /** The installation did not accept the browser's answer, or it was not for this sign-in. */
    NOT_ACCEPTED,
    NO_BROWSER,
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
        /** Returns null for a programming error. */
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
