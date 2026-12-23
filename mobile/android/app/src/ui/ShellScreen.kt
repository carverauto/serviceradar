package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.padding
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.design.Spacing

/** The installation the user is signed in to. The app has nothing to show of it yet, and says so. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ShellScreen(state: AppState.Ready, onOpen: (Feature) -> Unit, onAdd: () -> Unit) {
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.app_name)) },
                actions = { AccountMenu(state, onOpen, onAdd) },
            )
        },
    ) { padding ->
        Text(stringResource(R.string.not_built_yet), Modifier.padding(padding).padding(Spacing.medium))
    }
}
