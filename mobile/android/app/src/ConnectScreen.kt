package com.serviceradar.mobile

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.core.InstallationAddress

/** First launch: the user enters the address of their installation. */
@Composable
fun ConnectScreen() {
    var input by rememberSaveable { mutableStateOf("") }
    val address = runCatching { InstallationAddress.parse(input) }.getOrNull()

    MaterialTheme {
        OutlinedTextField(
            value = input,
            onValueChange = { input = it },
            modifier = Modifier.safeDrawingPadding().padding(16.dp).fillMaxWidth(),
            label = { Text(stringResource(R.string.installation_address)) },
            placeholder = { Text("serviceradar.example.com") },
            supportingText = { address?.let { Text(it.origin) } },
            singleLine = true,
        )
    }
}
