package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.padding
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.AppState
import com.serviceradar.mobile.appmodel.Availability
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.tabs.CamerasTab
import com.serviceradar.mobile.tabs.DashboardsTab
import com.serviceradar.mobile.tabs.DevicesTab
import com.serviceradar.mobile.tabs.HomeTab
import com.serviceradar.mobile.tabs.ObserveTab

/** The tabs of the installation the user is signed in to. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ShellScreen(state: AppState.Ready, onSignOut: () -> Unit, onInstallations: () -> Unit, onAdd: () -> Unit) {
    var chosen by rememberSaveable { mutableStateOf(Tab.HOME) }
    // A refresh can take the permission for the chosen tab away.
    val current = chosen.takeIf { it in state.areas.tabs } ?: Tab.HOME

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(stringResource(current.title)) },
                actions = { AccountMenu(state, onSignOut, onInstallations, onAdd) },
            )
        },
        bottomBar = {
            NavigationBar {
                for (tab in state.areas.tabs) {
                    NavigationBarItem(
                        selected = tab == current,
                        onClick = { chosen = tab },
                        // The label names the tab.
                        icon = { Icon(painterResource(tab.icon), contentDescription = null) },
                        label = { Text(stringResource(tab.title)) },
                    )
                }
            }
        },
    ) { padding -> TabContent(current, state, Modifier.padding(padding)) }
}

@Composable
private fun TabContent(tab: Tab, state: AppState.Ready, modifier: Modifier) {
    val availability = state.areas[tab] ?: return
    if (availability != Availability.AVAILABLE) {
        TabText(unavailableText(tab.title, availability), modifier)
        return
    }
    when (tab) {
        Tab.HOME -> HomeTab(state, modifier)
        Tab.DASHBOARDS -> DashboardsTab(state, modifier)
        Tab.DEVICES -> DevicesTab(state, modifier)
        Tab.OBSERVE -> ObserveTab(state, modifier)
        Tab.CAMERAS -> CamerasTab(state, modifier)
    }
}

private val Tab.title: Int
    get() = when (this) {
        Tab.HOME -> R.string.home
        Tab.DASHBOARDS -> R.string.dashboards
        Tab.DEVICES -> R.string.devices
        Tab.OBSERVE -> R.string.observe
        Tab.CAMERAS -> R.string.cameras
    }

private val Tab.icon: Int
    get() = when (this) {
        Tab.HOME -> R.drawable.ic_home
        Tab.DASHBOARDS -> R.drawable.ic_dashboards
        Tab.DEVICES -> R.drawable.ic_devices
        Tab.OBSERVE -> R.drawable.ic_observe
        Tab.CAMERAS -> R.drawable.ic_cameras
    }
