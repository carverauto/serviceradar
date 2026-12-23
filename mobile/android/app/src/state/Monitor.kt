package com.serviceradar.mobile.state

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.PullToRefreshDefaults
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.appmodel.screens.AlertScreen
import com.serviceradar.mobile.appmodel.screens.Screen
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.explore.AlertAction
import com.serviceradar.mobile.explore.state.AlertBand
import com.serviceradar.mobile.explore.state.InstallationState
import com.serviceradar.mobile.ui.AlertBar
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.UndoStrip
import com.serviceradar.mobile.ui.rememberNow
import java.time.Instant

/** The state of the installation and the time that belongs to it. */
@Composable
fun rememberMonitor(screens: Screens): Pair<InstallationState, Instant> {
    val state by screens.monitor.state.collectAsState()
    return state to rememberNow(state)
}

/** The critical alert that nobody has, on the tabs that say nothing about it. [isLast] when no tabs stand below it. */
@Composable
fun RedBar(band: AlertBand?, tab: Tab, screen: Screen?, screens: Screens, isLast: Boolean) {
    val alert = band?.alert ?: return
    val id = alert.id ?: return
    val waiting by screens.alerts.undo.collectAsState()
    // The page of an alert has its own buttons, and Undo needs the place.
    if (tab == Tab.HOME || tab == Tab.ALERTS || screen is AlertScreen || waiting != null) return
    val changing by screens.alerts.changing.collectAsState()
    val end = if (isLast) Modifier.background(LocalPalette.current.field.critical).navigationBarsPadding() else Modifier
    val mayChange = screens.monitor.state.collectAsState().value.access.canChangeAlerts
    AlertBar(
        alert.title,
        band.shortDetail,
        onOpen = { screens.openAlert(tab, id, alert.title) },
        onAcknowledge = { screens.alerts.change(id, alert.title, AlertAction.Acknowledge) }.takeIf { mayChange },
        end,
        isBusy = id in changing,
    )
}

/** Several alerts can be taken back before they are sent. */
@Composable
fun UndoAcknowledge(screens: Screens) {
    val waiting by screens.alerts.undo.collectAsState()
    waiting?.let { UndoStrip(it.alerts.size, it.seconds, screens.alerts::takeBack, Modifier.padding(12.dp)) }
}

/** Pulling asks for the state again. [hasStatusBar] is for a page that begins at the top of the screen. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun RefreshBox(
    isAsking: Boolean,
    onRefresh: () -> Unit,
    modifier: Modifier = Modifier,
    hasStatusBar: Boolean = true,
    content: @Composable () -> Unit,
) {
    // The app also asks by itself, which nobody needs to see.
    var isPulled by remember { mutableStateOf(false) }
    LaunchedEffect(isAsking) { if (!isAsking) isPulled = false }
    val pull = rememberPullToRefreshState()
    PullToRefreshBox(
        isRefreshing = isPulled && isAsking,
        onRefresh = {
            isPulled = true
            onRefresh()
        },
        modifier = modifier,
        state = pull,
        indicator = {
            PullToRefreshDefaults.Indicator(
                pull,
                isRefreshing = isPulled && isAsking,
                Modifier.align(Alignment.TopCenter).then(if (hasStatusBar) Modifier.statusBarsPadding() else Modifier),
            )
        },
    ) { content() }
}
