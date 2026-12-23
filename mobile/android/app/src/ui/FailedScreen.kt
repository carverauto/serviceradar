package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppModel
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.Problem
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.title

/** Says what is wrong and offers every way on that makes sense. */
@Composable
fun FailedScreen(state: AppState.Failed, model: AppModel, onInstallations: () -> Unit) {
    val installation = state.installation
    MessageScreen(state.failure.title) {
        // Before a list is read, only the phone can have failed.
        MessageText(state.failure.message(installation?.displayName ?: stringResource(R.string.this_device)))
        PillButton(stringResource(R.string.try_again), model::retry, Modifier.fillMaxWidth(), PillKind.MAIN)
        if (state.failure.problem == Problem.SAVED_LIST_UNREADABLE) {
            StartOverButton(model::startOver)
        }
        if (installation != null) {
            PillButton(stringResource(R.string.installations), onInstallations, Modifier.fillMaxWidth())
        }
    }
}

@Composable
private fun StartOverButton(onStartOver: () -> Unit) {
    var isAsking by rememberSaveable { mutableStateOf(false) }
    PillButton(stringResource(R.string.start_over), { isAsking = true }, Modifier.fillMaxWidth())
    if (!isAsking) return
    ConfirmDialog(
        title = stringResource(R.string.start_over_title),
        text = stringResource(R.string.start_over_message),
        confirm = stringResource(R.string.remove_all),
        onConfirm = onStartOver,
        onClose = { isAsking = false },
    )
}
