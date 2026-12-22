package com.serviceradar.mobile.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.core.InstallationAddress.Problem

/** The user enters the address of an installation. [onCancel] is null when there is nothing to go back to. */
@Composable
fun ConnectScreen(state: AppState.Connect, onConnect: (String) -> Unit, onCancel: (() -> Unit)?) {
    var input by rememberSaveable(state.input) { mutableStateOf(state.input) }
    val problem = state.problem.takeIf { input == state.input }

    BackHandler(enabled = onCancel != null) { onCancel?.invoke() }
    MessageScreen(stringResource(R.string.connect_title)) {
        OutlinedTextField(
            value = input,
            onValueChange = { input = it },
            modifier = Modifier.fillMaxWidth(),
            label = { Text(stringResource(R.string.installation_address)) },
            placeholder = { Text(stringResource(R.string.address_example)) },
            supportingText = problem?.let { { Text(stringResource(it.message)) } },
            isError = problem != null,
            keyboardOptions =
                KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go),
            keyboardActions = KeyboardActions(onGo = { onConnect(input) }),
            singleLine = true,
        )
        Button({ onConnect(input) }, Modifier.fillMaxWidth()) { Text(stringResource(R.string.connect)) }
        onCancel?.let { TextButton(it, Modifier.fillMaxWidth()) { Text(stringResource(R.string.cancel)) } }
    }
}

private val Problem.message: Int
    get() = when (this) {
        Problem.EMPTY -> R.string.address_empty
        Problem.INSECURE_SCHEME -> R.string.address_insecure
        Problem.EMBEDDED_CREDENTIALS -> R.string.address_credentials
        Problem.INVALID -> R.string.address_invalid
    }
