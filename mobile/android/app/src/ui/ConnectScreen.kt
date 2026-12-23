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
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.ConnectProblem
import com.serviceradar.mobile.appmodel.message

/**
 * The user enters the address of an installation, and sees here what became of the [sent] one.
 * [onCancel] is null when there is nothing to stop or to go back to.
 */
@Composable
fun ConnectScreen(
    sent: String,
    problem: ConnectProblem?,
    isChecking: Boolean,
    isFirst: Boolean,
    onConnect: (String) -> Unit,
    onCancel: (() -> Unit)?,
) {
    var input by rememberSaveable(sent) { mutableStateOf(sent) }
    // It is about the text that was sent.
    val message = problem?.takeIf { input == sent }?.message

    BackHandler(enabled = onCancel != null) { onCancel?.invoke() }
    MessageScreen(stringResource(if (isFirst) R.string.app_name else R.string.add_installation)) {
        OutlinedTextField(
            value = input,
            onValueChange = { input = it },
            modifier = Modifier.fillMaxWidth(),
            enabled = !isChecking,
            label = { Text(stringResource(R.string.installation_address)) },
            placeholder = { Text(stringResource(R.string.address_example)) },
            supportingText = {
                Text(
                    message ?: stringResource(R.string.address_hint),
                    Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                )
            },
            isError = message != null,
            keyboardOptions =
                KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go),
            keyboardActions = KeyboardActions(onGo = { onConnect(input) }),
            singleLine = true,
        )
        Button({ onConnect(input) }, Modifier.fillMaxWidth(), enabled = !isChecking && input.isNotEmpty()) {
            Text(stringResource(if (isChecking) R.string.checking_address else R.string.connect))
        }
        onCancel?.let { TextButton(it, Modifier.fillMaxWidth()) { Text(stringResource(R.string.cancel)) } }
    }
}
