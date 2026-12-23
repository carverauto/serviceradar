package com.serviceradar.mobile.state

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.state.age
import com.serviceradar.mobile.observe.Place
import com.serviceradar.mobile.ui.AlertRow
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.drawing.AlertSign
import java.time.Instant

/** An alert in a list. A tap opens it. [age] stands in place of how long it is there. */
@Composable
internal fun AlertLine(alert: Alert, detail: String, now: Instant, age: String? = null, onOpen: (Alert) -> Unit) =
    AlertRow(alert.sign(now), alert.title, detail, age ?: alert.age(now), { onOpen(alert) })

internal fun Alert.sign(now: Instant): AlertSign = when {
    isResolved -> AlertSign.RESOLVED
    isSnoozed(now) -> AlertSign.SNOOZED
    isCritical -> AlertSign.CRITICAL
    severity == Severity.WARNING -> AlertSign.WARNING
    else -> AlertSign.INFO
}

/** Opens [alert] in the place of the one that is [opened] next to its list. */
internal fun Place.openAlert(alert: Alert, opened: AlertScreen?) {
    val id = alert.id ?: return
    if (id == opened?.id) return
    if (opened != null) screens.back(tab)
    screens.openAlert(tab, id, alert.title)
}

/** The title of a page that has nothing to say about a fault, such as "No open alerts". */
@Composable
internal fun PageTitle(text: String, modifier: Modifier = Modifier) = Text(
    text,
    modifier.semantics { heading() },
    color = LocalPalette.current.ink,
    overflow = TextOverflow.Ellipsis,
    maxLines = 2,
    style = TypeScale.pageTitle,
)

/** A quiet sentence in place of a list. */
@Composable
internal fun PageText(text: String, modifier: Modifier = Modifier) = Text(
    text,
    modifier.padding(horizontal = LocalPageSide.current),
    color = LocalPalette.current.muted,
    style = TypeScale.body,
)

/** Leads to more than the page shows. Beside a title, [isAtEnd] keeps it at the end of the page. */
@Composable
internal fun PageLink(text: String, onOpen: () -> Unit, modifier: Modifier = Modifier, isAtEnd: Boolean = false) =
    TextButton(
        onOpen,
        // The button has 12 dp around its text.
        modifier.heightIn(min = 48.dp)
            .then(
                if (isAtEnd) {
                    Modifier.offset(x = 12.dp)
                } else {
                    Modifier.padding(
                        horizontal =
                            LocalPageSide.current - 12.dp,
                    )
                },
            ),
    ) {
        Text(text, color = LocalPalette.current.brand, style = TypeScale.label)
    }

/** The ground of the page behind the status bar, once the page has moved up under it. */
@Composable
internal fun StatusBarGround() =
    Spacer(Modifier.fillMaxWidth().background(LocalPalette.current.canvas).statusBarsPadding())
