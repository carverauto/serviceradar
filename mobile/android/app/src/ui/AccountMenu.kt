package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppState

/** Who is signed in where, and the ways to change that. */
@Composable
fun AccountMenu(state: AppState.Ready, onSignOut: () -> Unit, onInstallations: () -> Unit, onAdd: () -> Unit) {
    var isOpen by remember { mutableStateOf(false) }

    @Composable
    fun Item(label: Int, action: () -> Unit) = DropdownMenuItem(
        text = { Text(stringResource(label)) },
        onClick = {
            isOpen = false
            action()
        },
    )

    Box {
        IconButton({ isOpen = true }) {
            Icon(painterResource(R.drawable.ic_account), stringResource(R.string.account))
        }
        DropdownMenu(isOpen, onDismissRequest = { isOpen = false }) {
            Column(Modifier.padding(horizontal = 12.dp, vertical = 8.dp)) {
                val (name, email) = state.account
                Text(name.ifEmpty { stringResource(R.string.signed_in) }, style = MaterialTheme.typography.titleMedium)
                if (email.isNotEmpty() && email != name) Text(email, style = MaterialTheme.typography.bodyMedium)
                Text(state.installation.displayName, style = MaterialTheme.typography.bodyMedium)
            }
            HorizontalDivider()
            Item(R.string.switch_installation, onInstallations)
            Item(R.string.add_installation, onAdd)
            Item(R.string.sign_out, onSignOut)
        }
    }
}
