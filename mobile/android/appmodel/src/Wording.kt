package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.dashboards.needsStarRocks
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.explore.SrqlText

// The iOS app says the same.

val Failure.title: String
    get() = when (problem) {
        Problem.NOT_SERVICERADAR -> "Not a ServiceRadar installation"
        Problem.APP_TOO_OLD -> "Update this app"
        Problem.SERVER_TOO_OLD -> "The installation needs an update"
        Problem.PASSIVE_PROXY, Problem.SIGN_IN_UNAVAILABLE -> "App sign-in is not available"
        Problem.OFFLINE -> "No connection"
        Problem.UNTRUSTED_CERTIFICATE -> "Certificate not trusted"
        Problem.SERVER_UNAVAILABLE -> "Not available right now"
        Problem.NOT_ALLOWED -> "No access"
        Problem.STORAGE_UNAVAILABLE -> "Storage not available"
        Problem.SAVED_LIST_UNREADABLE -> "Saved installations cannot be read"
        Problem.UNEXPECTED_ANSWER -> "Unexpected answer"
    }

/** What happened at the installation with this [name], and what the user can do. */
fun Failure.message(name: String): String = when (problem) {
    Problem.NOT_SERVICERADAR -> "$name did not answer as a ServiceRadar installation. Check the address."

    Problem.APP_TOO_OLD -> "$name is newer than this app supports. Update the app, then try again."

    Problem.SERVER_TOO_OLD -> "$name is older than this app supports. Ask its administrator to update it."

    Problem.PASSIVE_PROXY ->
        "$name is behind a gateway that signs users in and blocks the app. Use it in the browser."

    Problem.SIGN_IN_UNAVAILABLE -> "$name does not allow sign-in from the app. Use it in the browser."

    Problem.OFFLINE -> "$name cannot be reached. Check your connection, then try again."

    Problem.UNTRUSTED_CERTIFICATE ->
        "This device does not trust the certificate of $name. If your organization issues its own " +
            "certificates, install its certificate authority on this device."

    Problem.SERVER_UNAVAILABLE -> "$name cannot answer right now. Try again in ${wait(waitMinutes)}."

    Problem.NOT_ALLOWED -> "Your account may not use the app on $name. Ask its administrator for access."

    Problem.STORAGE_UNAVAILABLE ->
        "The app could not use this device's protected storage. Unlock the device, then try again."

    Problem.SAVED_LIST_UNREADABLE ->
        "Try again, or start over. Starting over removes all installations from this device and signs you out of them."

    Problem.UNEXPECTED_ANSWER -> "$name sent an answer this app does not understand. Try again later."
}

/** The same for the answer to [query]. */
fun ApiException.message(name: String, query: String): String =
    if (needsStarRocks && SrqlText.entity(query) == ExploreList.FLOWS.entity) {
        "This installation keeps no flows."
    } else {
        message(name)
    }

/** Why a screen of the installation with this [name] could not load or change something. */
fun ApiException.message(name: String): String = when (this) {
    is ApiException.Rejected -> when (reason) {
        "starrocks_required" -> "This installation does not keep this data."
        null -> "$name did not accept the request."
        else -> reason.orEmpty()
    }

    is ApiException.Forbidden -> "Your account may not see this. Ask an administrator of $name for access."

    is ApiException.NotFound -> "This is no longer on $name. It may have been moved or deleted."

    is ApiException.SessionEnded -> SignInNotice.SESSION_ENDED.message

    else -> checkNotNull(Failure.of(this)).message(name)
}

/** Why the installation does not offer the [area], such as "Flows". Null when it does. */
fun Availability.message(area: String): String? = when (this) {
    Availability.AVAILABLE -> null
    Availability.UNAVAILABLE -> "$area are not available on this installation."
}

val SignInNotice.message: String
    get() = when (this) {
        SignInNotice.SESSION_ENDED ->
            "Your session ended. It reached its time limit, or it was ended on the installation. Sign in again."

        SignInNotice.NOT_ACCEPTED -> "The sign-in was not accepted. Try again."

        SignInNotice.NO_BROWSER -> "The sign-in page could not be opened. Try again."
    }

val ConnectProblem.message: String
    get() = when (this) {
        is ConnectProblem.CheckFailed -> failure.message(address.displayName)

        is ConnectProblem.NotAnAddress -> when (problem) {
            InstallationAddress.Problem.EMPTY -> "Enter the address of your installation."
            InstallationAddress.Problem.INSECURE_SCHEME -> "The address must start with https://."
            InstallationAddress.Problem.EMBEDDED_CREDENTIALS -> "Enter the address without a user name or password."
            InstallationAddress.Problem.INVALID -> "This is not a valid address."
        }
    }

private fun wait(minutes: Int?): String = when (minutes) {
    null -> "a moment"
    1 -> "a minute"
    else -> "$minutes minutes"
}
