package com.serviceradar.mobile.ui

import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R

/** Asks before something that cannot be undone. [onClose] follows every choice. */
@Composable
fun ConfirmDialog(title: String, text: String, confirm: String, onConfirm: () -> Unit, onClose: () -> Unit) {
    AlertDialog(
        onDismissRequest = onClose,
        confirmButton = {
            TextButton(
                {
                    onConfirm()
                    onClose()
                },
            ) { Text(confirm) }
        },
        dismissButton = { TextButton(onClose) { Text(stringResource(R.string.cancel)) } },
        title = { Text(title) },
        text = { Text(text) },
    )
}

/** Says that something did not work. */
@Composable
fun MessageDialog(title: String, text: String, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        confirmButton = { TextButton(onDismiss) { Text(stringResource(R.string.ok)) } },
        title = { Text(title) },
        text = { Text(text) },
    )
}

/** Says that the browser did not open. */
@Composable
fun PageNotOpened(onDismiss: () -> Unit) =
    MessageDialog(stringResource(R.string.page_not_opened_title), stringResource(R.string.page_not_opened), onDismiss)
