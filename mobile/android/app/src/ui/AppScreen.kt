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
import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.appmodel.Registry
import com.serviceradar.mobile.appmodel.displayName

/** Shows the screen that [model] is on, or the list of installations over it. */
@Composable
fun AppScreen(model: AppModel) {
    val registry by model.registry.collectAsState()
    // What the user does over the screen below. Only the installations are managed there.
    var over by rememberSaveable { mutableStateOf<Feature?>(null) }

    val notRemoved by model.notRemoved.collectAsState()
    notRemoved?.let {
        val text = stringResource(R.string.not_removed, it.displayName)
        MessageDialog(stringResource(R.string.not_removed_title), text, model::dismissNotRemoved)
    }

    val saved = registry?.takeIf { it.installations.isNotEmpty() }
    // The list closes with its last entry, and stays closed when another one is added.
    LaunchedEffect(registry) { if (registry?.installations?.isEmpty() == true) over = null }

    fun open(feature: Feature) = when (feature) {
        Feature.MANAGE_INSTALLATIONS -> over = feature
        Feature.SESSION_END -> model.signOut()
        else -> Unit
    }

    val listed = saved.takeIf { over == Feature.MANAGE_INSTALLATIONS }
    // The screen below stays, so that the user comes back to the same tab.
    Box {
        CurrentScreen(model, saved, isCovered = listed != null, ::open)
        listed?.let { InstallationsScreen(it, model, onClose = { over = null }) }
    }
}

@Composable
private fun CurrentScreen(model: AppModel, saved: Registry?, isCovered: Boolean, onOpen: (Feature) -> Unit) {
    val state by model.state.collectAsState()
    val isFirst = saved == null
    val isProvisional = state.installation != null && saved?.find(state.installation?.id) == null
    val openInstallations = { onOpen(Feature.MANAGE_INSTALLATIONS) }.takeIf { !isFirst }
    val changeAddress = model::cancelAdding.takeIf { isProvisional }
    when (val now = state) {
        AppState.Starting -> WaitingScreen(stringResource(R.string.loading))

        is AppState.Connect -> ConnectScreen(
            now.input,
            now.problem,
            isChecking = false,
            isFirst,
            model::connect,
            model::cancelAdding.takeIf { !isFirst },
        )

        is AppState.Checking ->
            ConnectScreen(now.input, problem = null, isChecking = true, isFirst, model::connect, model::cancelAdding)

        is AppState.SignIn ->
            SignInScreen(now.installation, now.notice, isBusy = false, model::signIn, openInstallations, changeAddress)

        is AppState.SigningIn ->
            SignInScreen(
                now.installation,
                notice = null,
                isBusy = true,
                model::signIn,
                openInstallations,
                changeAddress,
            )

        is AppState.Loading -> WaitingScreen(
            stringResource(R.string.opening, now.installation.displayName),
            if (isFirst) R.string.change_address else R.string.installations,
            openInstallations ?: model::cancelAdding,
        )

        // Another installation starts with fresh tabs.
        is AppState.Ready -> key(now.installation.id) {
            ShellScreen(now, isCovered, onOpen, onAdd = model::addInstallation)
        }

        is AppState.SigningOut -> WaitingScreen(
            stringResource(R.string.signing_out, now.installation.displayName),
            R.string.installations.takeIf { !isFirst },
            openInstallations ?: {},
        )

        is AppState.Failed -> FailedScreen(now, model, openInstallations, changeAddress)
    }
}
