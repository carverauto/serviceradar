package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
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
import com.serviceradar.mobile.design.TypeScale

/** A screen with one message or question. It scrolls when large text does not fit. */
@Composable
fun MessageScreen(title: String, content: @Composable ColumnScope.() -> Unit) = StartPage {
    BrandMark(size = 56.dp)
    Text(
        title,
        Modifier.padding(top = Spacing.small).semantics { heading() },
        color = LocalPalette.current.ink,
        style = TypeScale.pageTitle,
    )
    content()
}

/** The words of a [MessageScreen]. They can change while the user reads them. */
@Composable
fun MessageText(text: String) = Text(
    text,
    Modifier.padding(bottom = Spacing.small).semantics { liveRegion = LiveRegionMode.Polite },
    color = LocalPalette.current.muted,
    style = TypeScale.body,
)

/** Says what the app waits for. [action] is the text of a way out, for a network that never answers. */
@Composable
fun WaitingScreen(message: String, action: Int? = null, onAction: () -> Unit = {}) = StartPage {
    val center = Modifier.align(Alignment.CenterHorizontally)
    BrandMark(center, size = 72.dp)
    Row(
        center.padding(top = Spacing.small).semantics { liveRegion = LiveRegionMode.Polite },
        Arrangement.spacedBy(12.dp),
        Alignment.CenterVertically,
    ) {
        // The text says it all.
        CircularProgressIndicator(Modifier.size(20.dp).clearAndSetSemantics {}, strokeWidth = 2.dp)
        Text(message, color = LocalPalette.current.muted, style = TypeScale.body)
    }
    action?.let { TextButton(onAction, center) { Text(stringResource(it), style = TypeScale.label) } }
}

@Composable
private fun StartPage(content: @Composable ColumnScope.() -> Unit) =
    Surface(Modifier.fillMaxSize(), color = LocalPalette.current.canvas) {
        Box(Modifier.safeDrawingPadding(), contentAlignment = Alignment.Center) {
            Column(
                Modifier.verticalScroll(rememberScrollState())
                    .padding(horizontal = LocalPageSide.current, vertical = Spacing.large)
                    .widthIn(max = 480.dp).fillMaxWidth(),
                Arrangement.spacedBy(Spacing.medium),
                content = content,
            )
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
