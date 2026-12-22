package com.serviceradar.mobile.observe

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ListItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.disabled
import androidx.compose.ui.semantics.semantics
import com.serviceradar.mobile.appmodel.Areas
import com.serviceradar.mobile.appmodel.ObserveItem
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.WebPath
import com.serviceradar.mobile.ui.LocalPalette

/** Where the screens of devices, observability data and alerts are shown, and what they can do there. */
class Place(
    val tab: Tab,
    val screens: Screens,
    val areas: Areas,
    /** The name of the installation. */
    val installation: String,
    /** Tells the user why a request failed. */
    val describe: (ApiException) -> String,
    val openPage: (WebPath) -> Unit,
)

/** The menu of the Observe tab. A list that the installation cannot fill says why. */
@Composable
fun ObserveContent(place: Place, modifier: Modifier = Modifier) =
    Column(modifier.verticalScroll(rememberScrollState())) {
        for (item in place.areas.observe) {
            when (item) {
                is ObserveItem.OfList -> {
                    val reason = item.availability.message(item.title)
                    val open = { place.screens.openList(place.tab, item.list) }
                    MenuRow(item.title, reason, open.takeIf { reason == null })
                }

                ObserveItem.Query -> MenuRow(item.title) { place.screens.openEditor(place.tab) }

                ObserveItem.SavedQueries -> MenuRow(item.title) { place.screens.openSavedQueries(place.tab) }
            }
        }
    }

/** [onOpen] is null when the row leads nowhere. */
@Composable
internal fun MenuRow(title: String, detail: String? = null, onOpen: (() -> Unit)?) {
    val action =
        if (onOpen ==
            null
        ) {
            Modifier.semantics(mergeDescendants = true) { disabled() }
        } else {
            Modifier.clickable(onClick = onOpen)
        }
    ListItem(action, supportingContent = detail?.let { { Text(it) } }) {
        Text(title, color = if (onOpen == null) LocalPalette.current.muted else LocalPalette.current.ink)
    }
    HorizontalDivider()
}
