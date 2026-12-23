package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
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
import com.serviceradar.mobile.appmodel.displayName
import com.serviceradar.mobile.design.Spacing

/** Shows the screen that [model] is on, or the list of installations or the page about the app over it. */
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
        Feature.MANAGE_INSTALLATIONS, Feature.ABOUT -> over = feature
        Feature.SESSION_END -> model.signOut()
        else -> Unit
    }

    val listed = saved.takeIf { over == Feature.MANAGE_INSTALLATIONS }
    val isAbout = over == Feature.ABOUT
    // The screen below stays, so that the user comes back to the same tab.
    CompositionLocalProvider(LocalPageSide provides if (isWide()) Spacing.wideSide else Spacing.side) {
        Box {
            CurrentScreen(model, isFirst = saved == null, isCovered = listed != null || isAbout, ::open)
            listed?.let { InstallationsScreen(it, model, onClose = { over = null }) }
            if (isAbout) AboutScreen(onClose = { over = null })
        }
    }
}

@Composable
private fun CurrentScreen(model: AppModel, isFirst: Boolean, isCovered: Boolean, onOpen: (Feature) -> Unit) {
    val state by model.state.collectAsState()
    val openInstallations = { onOpen(Feature.MANAGE_INSTALLATIONS) }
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
            SignInScreen(now.installation, now.notice, isBusy = false, model::signIn, openInstallations)

        is AppState.SigningIn ->
            SignInScreen(now.installation, notice = null, isBusy = true, model::signIn, openInstallations)

        is AppState.Loading -> WaitingScreen(
            stringResource(R.string.opening, now.installation.displayName),
            R.string.installations,
            openInstallations,
        )

        // Another installation starts with fresh tabs.
        is AppState.Ready -> key(now.installation.id) {
            ShellScreen(now, isCovered, onOpen, onAdd = model::addInstallation)
        }

        is AppState.SigningOut -> WaitingScreen(
            stringResource(R.string.signing_out, now.installation.displayName),
            R.string.installations,
            openInstallations,
        )

        is AppState.Failed -> FailedScreen(now, model, openInstallations)
    }
}
