package com.serviceradar.mobile.observe

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.serviceradar.mobile.R
import com.serviceradar.mobile.appmodel.Availability
import com.serviceradar.mobile.appmodel.ObserveItem
import com.serviceradar.mobile.appmodel.message
import com.serviceradar.mobile.appmodel.screens.CatalogView
import com.serviceradar.mobile.appmodel.screens.ExploreScreen
import com.serviceradar.mobile.appmodel.screens.HomeDashboard
import com.serviceradar.mobile.dashboards.FolderPage
import com.serviceradar.mobile.dashboards.PagedList
import com.serviceradar.mobile.design.Radius
import com.serviceradar.mobile.design.Spacing
import com.serviceradar.mobile.design.TypeScale
import com.serviceradar.mobile.explore.ExploreList
import com.serviceradar.mobile.tabs.CatalogActions
import com.serviceradar.mobile.tabs.CatalogRow
import com.serviceradar.mobile.ui.CenteredProgress
import com.serviceradar.mobile.ui.LocalPageSide
import com.serviceradar.mobile.ui.LocalPalette
import com.serviceradar.mobile.ui.Notice
import com.serviceradar.mobile.ui.PageRow
import com.serviceradar.mobile.ui.SectionHeader
import com.serviceradar.mobile.ui.TabText

/** Dashboards, and all data that the user may ask for. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ExploreContent(screen: ExploreScreen, place: Place, actions: CatalogActions, modifier: Modifier = Modifier) {
    val favorites = screen.favorites
    val dashboards = favorites?.let { dashboards(it, screen.homeDashboard, place, actions) }
    val page = @Composable {
        LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = Spacing.large)) {
            dashboards?.invoke(this) ?: noDashboards(place.areas.dashboards)
            item(key = "data") { SectionHeader(stringResource(R.string.data)) }
            items(place.areas.observe) { DataRow(it, place) }
        }
    }
    if (favorites == null) {
        page()
    } else {
        val state by favorites.state.collectAsState()
        val isRefreshing = CatalogView.favorites(state, place.describe).isRefreshing
        PullToRefreshBox(isRefreshing, favorites::refresh, modifier.fillMaxSize()) { page() }
    }
}

/** Why the installation shows none. Nothing at all for a user who may not see them. */
private fun LazyListScope.noDashboards(reason: Availability?) {
    if (reason == null) return
    item(key = "dashboards") {
        val title = stringResource(R.string.dashboards)
        SectionHeader(title)
        reason.message(title)?.let { TabText(it) }
    }
}

/** The dashboard that the user chose as home, the favorites, and the way to all others. */
@Composable
private fun dashboards(
    list: PagedList<Int, FolderPage>,
    home: HomeDashboard?,
    place: Place,
    actions: CatalogActions,
): LazyListScope.() -> Unit {
    val state by list.state.collectAsState()
    val view = remember(state) { CatalogView.favorites(state, place.describe) }
    return {
        item(key = "search") { SearchButton { place.screens.openSearch(place.tab) } }
        item(key = "dashboards") { SectionHeader(stringResource(R.string.dashboards)) }
        home?.let {
            item(key = "home") {
                val open = { place.screens.openHomeDashboard(place.tab, it) }
                PageRow(it.title, open, detail = stringResource(R.string.home_dashboard), icon = R.drawable.ic_home)
            }
        }
        items(view.sections.flatMap { it.rows }, key = { it.key }) { CatalogRow(it, actions) }
        if (view.isLoading) item(key = "loading") { CenteredProgress() }
        (view.notice ?: view.message.takeIf { view.canRetry })?.let {
            item(key = "failure") { Notice(it, list::retry, Modifier.padding(vertical = Spacing.small)) }
        }
        view.message?.takeIf { !view.canRetry && home == null }?.let { item(key = "none") { TabText(it) } }
        if (view.hasMore) {
            item(key = "more") {
                LaunchedEffect(state.pages) { list.loadMore() }
                CenteredProgress()
            }
        }
        item(key = "all") {
            PageRow(stringResource(R.string.all_dashboards), {
                actions.openFolder(null, "")
            }, icon = R.drawable.ic_folder)
        }
    }
}

/** Looks like the field on the page that it opens. */
@Composable
private fun SearchButton(onOpen: () -> Unit) {
    val palette = LocalPalette.current
    val shape = RoundedCornerShape(Radius.control)
    Row(
        Modifier.padding(horizontal = LocalPageSide.current, vertical = Spacing.small).fillMaxWidth().clip(shape)
            .background(palette.selected).clickable(onClick = onOpen).heightIn(min = 50.dp)
            .padding(horizontal = Spacing.medium),
        Arrangement.spacedBy(12.dp),
        Alignment.CenterVertically,
    ) {
        Icon(painterResource(R.drawable.ic_search), contentDescription = null, tint = palette.muted)
        Text(stringResource(R.string.search_dashboards), color = palette.muted, style = TypeScale.body)
    }
}

/** A list that the installation cannot fill says why. */
@Composable
private fun DataRow(item: ObserveItem, place: Place) {
    val reason = (item as? ObserveItem.OfList)?.availability?.message(item.title)
    val open = {
        when (item) {
            is ObserveItem.OfList -> place.screens.openList(place.tab, item.list)
            ObserveItem.Query -> place.screens.openEditor(place.tab)
            ObserveItem.SavedQueries -> place.screens.openSavedQueries(place.tab)
        }
    }
    PageRow(item.title, open.takeIf { reason == null }, detail = reason, icon = item.icon)
}

private val ObserveItem.icon: Int
    get() = when (this) {
        is ObserveItem.OfList -> list.icon
        ObserveItem.Query -> R.drawable.ic_query
        ObserveItem.SavedQueries -> R.drawable.ic_saved
    }

internal val ExploreList.icon: Int
    get() = when (this) {
        ExploreList.DEVICES -> R.drawable.ic_devices
        ExploreList.ALERTS -> R.drawable.ic_alerts
        ExploreList.LOGS -> R.drawable.ic_logs
        ExploreList.EVENTS -> R.drawable.ic_events
        ExploreList.TRACES -> R.drawable.ic_traces
        ExploreList.METRICS -> R.drawable.ic_metrics
        ExploreList.FLOWS -> R.drawable.ic_flows
    }
