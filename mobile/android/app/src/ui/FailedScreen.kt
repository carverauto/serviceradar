package com.serviceradar.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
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
fun FailedScreen(
    state: AppState.Failed,
    model: AppModel,
    onInstallations: (() -> Unit)?,
    onChangeAddress: (() -> Unit)? = null,
) {
    val installation = state.installation
    BackHandler(enabled = onChangeAddress != null) { onChangeAddress?.invoke() }
    MessageScreen(state.failure.title) {
        // Before a list is read, only the phone can have failed.
        Text(state.failure.message(installation?.displayName ?: stringResource(R.string.this_device)))
        Button(model::retry, Modifier.fillMaxWidth()) { Text(stringResource(R.string.try_again)) }
        if (state.failure.problem == Problem.SAVED_LIST_UNREADABLE) {
            StartOverButton(model::startOver)
        }
        onChangeAddress?.let {
            TextButton(it, Modifier.fillMaxWidth()) { Text(stringResource(R.string.change_address)) }
        }
        if (installation != null && onInstallations != null) {
            TextButton(onInstallations, Modifier.fillMaxWidth()) { Text(stringResource(R.string.installations)) }
        }
    }
}

@Composable
private fun StartOverButton(onStartOver: () -> Unit) {
    var isAsking by rememberSaveable { mutableStateOf(false) }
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
