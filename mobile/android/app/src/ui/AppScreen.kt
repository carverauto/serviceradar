package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppModel
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.displayName

/** Shows the screen that [model] is on, or the list of installations over it. */
@Composable
fun AppScreen(model: AppModel) {
    val registry by model.registry.collectAsState()
    var showsInstallations by rememberSaveable { mutableStateOf(false) }

    val notRemoved by model.notRemoved.collectAsState()
    notRemoved?.let { NotRemovedDialog(it.displayName, model::dismissNotRemoved) }

    val saved = registry?.takeIf { it.installations.isNotEmpty() }
    // The list closes with its last entry, and stays closed when another one is added.
    LaunchedEffect(registry) { if (registry?.installations?.isEmpty() == true) showsInstallations = false }
    // The screen below stays, so that the user comes back to the same tab.
    Box {
        CurrentScreen(model, canCancelAdding = saved != null, openInstallations = { showsInstallations = true })
        if (showsInstallations && saved != null) {
            InstallationsScreen(saved, model, onClose = { showsInstallations = false })
        }
    }
}

@Composable
private fun CurrentScreen(model: AppModel, canCancelAdding: Boolean, openInstallations: () -> Unit) {
    val state by model.state.collectAsState()
    when (val now = state) {
        AppState.Starting -> WaitingScreen(stringResource(R.string.loading))

        is AppState.Connect -> ConnectScreen(now, model::connect, model::cancelAdding.takeIf { canCancelAdding })

        is AppState.Checking -> WaitingScreen(
            stringResource(R.string.checking, now.address.displayName),
            R.string.cancel,
            model::addInstallation,
        )

        is AppState.SignIn -> SignInScreen(now, model::signIn, openInstallations)

        is AppState.SigningIn -> WaitingScreen(
            stringResource(R.string.signing_in, now.installation.displayName),
            R.string.installations,
            openInstallations,
        )

        is AppState.Loading -> WaitingScreen(
            stringResource(R.string.opening, now.installation.displayName),
            R.string.installations,
            openInstallations,
        )

        // Another installation starts with fresh tabs.
        is AppState.Ready -> key(now.installation.id) {
            ShellScreen(now, model::signOut, openInstallations, model::addInstallation)
        }

        is AppState.SigningOut -> WaitingScreen(
            stringResource(R.string.signing_out, now.installation.displayName),
            R.string.installations,
            openInstallations,
        )

        is AppState.Failed -> FailedScreen(now, model, openInstallations)
    }
}
