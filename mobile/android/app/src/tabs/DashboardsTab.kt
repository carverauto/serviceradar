package com.serviceradar.mobile.tabs

import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.ui.TabText

@Composable
fun DashboardsTab(state: AppState.Ready, modifier: Modifier = Modifier) {
    TabText(stringResource(R.string.not_built_yet), modifier)
}
