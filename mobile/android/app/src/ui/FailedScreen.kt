package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppModel
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.Problem
import com.serviceradar.mobile.appmodel.displayName

/** Says what is wrong and offers every way on that makes sense. */
@Composable
fun FailedScreen(state: AppState.Failed, model: AppModel, onInstallations: () -> Unit) {
    val (title, message) = state.problem.text
    val step = state.during
    val name =
        when (step) {
            is AppState.Step.Check -> step.address.displayName
            else -> step.installation?.displayName.orEmpty()
        }
    val wait = state.waitMinutes

    MessageScreen(stringResource(title)) {
        Text(
            if (state.problem == Problem.SERVER_UNAVAILABLE && wait != null) {
                pluralStringResource(R.plurals.server_unavailable_wait, wait, wait, name)
            } else {
                stringResource(message, name)
            },
        )
        Button(model::retry, Modifier.fillMaxWidth()) { Text(stringResource(R.string.try_again)) }
        if (state.problem == Problem.SAVED_LIST_UNREADABLE) {
            StartOverButton(model::startOver)
        }
        if (step is AppState.Step.Check) {
            TextButton(model::addInstallation, Modifier.fillMaxWidth()) {
                Text(stringResource(R.string.change_address))
            }
        }
        if (step.installation != null) {
            TextButton(onInstallations, Modifier.fillMaxWidth()) { Text(stringResource(R.string.installations)) }
        }
    }
}

@Composable
private fun StartOverButton(onStartOver: () -> Unit) {
    var isAsking by remember { mutableStateOf(false) }
    TextButton({ isAsking = true }, Modifier.fillMaxWidth()) { Text(stringResource(R.string.start_over)) }
    if (!isAsking) return
    ConfirmDialog(
        title = stringResource(R.string.start_over_title),
        text = stringResource(R.string.start_over_message),
        confirm = stringResource(R.string.remove_all),
        onConfirm = onStartOver,
        onClose = { isAsking = false },
    )
}

/** The title and the message, which takes the name of the installation. */
private val Problem.text: Pair<Int, Int>
    get() = when (this) {
        Problem.NOT_SERVICERADAR -> R.string.not_serviceradar_title to R.string.not_serviceradar
        Problem.APP_TOO_OLD -> R.string.app_too_old_title to R.string.app_too_old
        Problem.SERVER_TOO_OLD -> R.string.server_too_old_title to R.string.server_too_old
        Problem.PASSIVE_PROXY -> R.string.sign_in_unavailable_title to R.string.passive_proxy
        Problem.SIGN_IN_UNAVAILABLE -> R.string.sign_in_unavailable_title to R.string.sign_in_unavailable
        Problem.OFFLINE -> R.string.offline_title to R.string.offline
        Problem.UNTRUSTED_CERTIFICATE -> R.string.untrusted_certificate_title to R.string.untrusted_certificate
        Problem.SERVER_UNAVAILABLE -> R.string.server_unavailable_title to R.string.server_unavailable
        Problem.NOT_ALLOWED -> R.string.not_allowed_title to R.string.not_allowed
        Problem.STORAGE_UNAVAILABLE -> R.string.storage_unavailable_title to R.string.storage_unavailable
        Problem.SAVED_LIST_UNREADABLE -> R.string.saved_list_unreadable_title to R.string.saved_list_unreadable
        Problem.UNEXPECTED_ANSWER -> R.string.unexpected_answer_title to R.string.unexpected_answer
    }
