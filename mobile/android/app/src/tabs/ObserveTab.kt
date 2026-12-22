package com.serviceradar.mobile.tabs

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.Availability
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.ui.TabText
import com.serviceradar.mobile.ui.unavailableText

/** Shows each part the user may use, and says why when the installation lacks it. */
@Composable
fun ObserveTab(state: AppState.Ready, modifier: Modifier = Modifier) {
    Column(modifier.verticalScroll(rememberScrollState())) {
        state.areas.observability?.let { Part(R.string.observability, it) }
        state.areas.flows?.let { Part(R.string.flows, it) }
    }
}

@Composable
private fun Part(name: Int, availability: Availability) {
    Text(
        stringResource(name),
        Modifier.padding(start = Spacing.medium, end = Spacing.medium, top = Spacing.medium).semantics { heading() },
        style = MaterialTheme.typography.titleMedium,
    )
    val isAvailable = availability == Availability.AVAILABLE
    TabText(if (isAvailable) stringResource(R.string.not_built_yet) else unavailableText(name, availability))
}
