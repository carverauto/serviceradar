package com.serviceradar.mobile.ui

import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.NavigationRail
import androidx.compose.material3.NavigationRailItem
import androidx.compose.material3.NavigationRailItemDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.Tab
import com.serviceradar.mobile.design.Status

/** The tabs that the user may open. [badge] is the number on Alerts. */
@Composable
fun TabBar(tabs: List<Tab>, chosen: Tab, badge: String?, onChoose: (Tab) -> Unit) {
    val palette = LocalPalette.current
    NavigationBar(containerColor = palette.surface, tonalElevation = 0.dp) {
        for (tab in tabs) {
            NavigationBarItem(
                selected = tab == chosen,
                onClick = { onChoose(tab) },
                icon = { TabIcon(tab, isChosen = tab == chosen, badge) },
                label = { TabLabel(tab, badge) },
                colors = NavigationBarItemDefaults.colors(
                    selectedIconColor = palette.brand,
                    selectedTextColor = palette.brand,
                    indicatorColor = palette.selected,
                    unselectedIconColor = palette.muted,
                    unselectedTextColor = palette.muted,
                ),
            )
        }
    }
}

/** The same at the side of a wide screen. */
@Composable
fun TabRail(tabs: List<Tab>, chosen: Tab, badge: String?, onChoose: (Tab) -> Unit) {
    val palette = LocalPalette.current
    NavigationRail(Modifier.fillMaxHeight().verticalScroll(rememberScrollState()), containerColor = palette.surface) {
        for (tab in tabs) {
            NavigationRailItem(
                selected = tab == chosen,
                onClick = { onChoose(tab) },
                icon = { TabIcon(tab, isChosen = tab == chosen, badge) },
                modifier = Modifier.padding(vertical = 4.dp),
                label = { TabLabel(tab, badge) },
                colors = NavigationRailItemDefaults.colors(
                    selectedIconColor = palette.brand,
                    selectedTextColor = palette.brand,
                    indicatorColor = palette.selected,
                    unselectedIconColor = palette.muted,
                    unselectedTextColor = palette.muted,
                ),
            )
        }
    }
}

/** A screen reader gets nothing of it, because the label names the tab. */
@Composable
private fun TabIcon(tab: Tab, isChosen: Boolean, badge: String?) {
    val icon = @Composable {
        Icon(painterResource(if (isChosen) tab.chosenIcon else tab.icon), contentDescription = null)
    }
    if (tab != Tab.ALERTS || badge == null) return icon()
    val critical = LocalPalette.current.status(Status.CRITICAL)
    BadgedBox(
        {
            Badge(containerColor = critical.fill, contentColor = LocalPalette.current.field.ink) {
                UsualSize { Text(badge) }
            }
        },
    ) { icon() }
}

/** Five names fit side by side only in their usual size, and the number on its symbol. */
@Composable
private fun UsualSize(content: @Composable () -> Unit) {
    val density = LocalDensity.current
    val usual = Density(density.density, minOf(density.fontScale, 1f))
    CompositionLocalProvider(LocalDensity provides usual, content = content)
}

@Composable
private fun TabLabel(tab: Tab, badge: String?) {
    val name = stringResource(tab.title)
    val words = badge?.takeIf { tab == Tab.ALERTS }?.let { stringResource(R.string.badge, name, it) } ?: name
    UsualSize { Text(name, Modifier.semantics { contentDescription = words }, maxLines = 1) }
}

val Tab.title: Int
    get() = when (this) {
        Tab.HOME -> R.string.home
        Tab.ALERTS -> R.string.alerts
        Tab.DEVICES -> R.string.devices
        Tab.CAMERAS -> R.string.cameras
        Tab.EXPLORE -> R.string.explore
    }

private val Tab.icon: Int
    get() = when (this) {
        Tab.HOME -> R.drawable.ic_home
        Tab.ALERTS -> R.drawable.ic_alerts
        Tab.DEVICES -> R.drawable.ic_devices
        Tab.CAMERAS -> R.drawable.ic_cameras
        Tab.EXPLORE -> R.drawable.ic_explore
    }

private val Tab.chosenIcon: Int
    get() = when (this) {
        Tab.HOME -> R.drawable.ic_home_on
        Tab.ALERTS -> R.drawable.ic_alerts_on
        Tab.DEVICES -> R.drawable.ic_devices_on
        Tab.CAMERAS -> R.drawable.ic_cameras_on
        Tab.EXPLORE -> R.drawable.ic_explore_on
    }
