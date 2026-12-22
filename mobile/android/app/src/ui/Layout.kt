package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.design.Spacing

/** A screen with one message or question. It scrolls when large text does not fit. */
@Composable
fun MessageScreen(title: String?, content: @Composable ColumnScope.() -> Unit) {
    Surface(Modifier.fillMaxSize()) {
        Box(Modifier.safeDrawingPadding(), contentAlignment = Alignment.Center) {
            Column(
                Modifier.verticalScroll(
                    rememberScrollState(),
                ).padding(Spacing.large).widthIn(max = 480.dp).fillMaxWidth(),
                verticalArrangement = Arrangement.spacedBy(Spacing.medium),
            ) {
                title?.let {
                    Text(it, Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineSmall)
                }
                content()
            }
        }
    }
}

/** Says what the app waits for. [action] is the text of a way out, for a network that never answers. */
@Composable
fun WaitingScreen(message: String, action: Int? = null, onAction: () -> Unit = {}) = MessageScreen(title = null) {
    // The text says it all.
    CircularProgressIndicator(Modifier.align(Alignment.CenterHorizontally).clearAndSetSemantics {})
    Text(
        message,
        Modifier.align(Alignment.CenterHorizontally).semantics { liveRegion = LiveRegionMode.Polite },
    )
    action?.let {
        TextButton(onAction, Modifier.align(Alignment.CenterHorizontally)) { Text(stringResource(it)) }
    }
}

/** Stands in for something that is on its way. */
@Composable
fun CenteredProgress(modifier: Modifier = Modifier) {
    val label = stringResource(R.string.loading)
    Box(modifier.fillMaxWidth().padding(Spacing.large), Alignment.Center) {
        CircularProgressIndicator(Modifier.clearAndSetSemantics { contentDescription = label })
    }
}
