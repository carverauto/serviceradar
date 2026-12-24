package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.Feature
import com.serviceradar.mobile.dashboards.PagedState
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.RowList
import com.serviceradar.mobile.explore.RowPage
import com.serviceradar.mobile.explore.device.DevicePage
import com.serviceradar.mobile.explore.device.DevicePorts
import com.serviceradar.mobile.explore.device.DeviceSection
import com.serviceradar.mobile.explore.device.PortChoice
import com.serviceradar.mobile.explore.device.PortRates
import com.serviceradar.mobile.explore.text
import java.time.Instant
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** All ports of a [device], as its page has them. */
class PortsScreen internal constructor(
    val device: DeviceScreen,
    choice: PortChoice,
    services: Services,
    private val scope: CoroutineScope,
) : Screen(Feature.DEVICE_DETAIL) {
    /** Those of the [choice], page by page, when the device has more than its page asks for. Empty otherwise. */
    val rows = RowList(services.srql, scope, services.clock)
    private val chosen = MutableStateFlow(choice)
    private var asksForRows = false

    val choice: StateFlow<PortChoice> = chosen.asStateFlow()

    override suspend fun whileShown() {
        if (!asksForRows && device.page.value.ports()?.hasMore == true) {
            asksForRows = true
            askForRows()
        }
        device.whileShown()
    }

    fun choose(choice: PortChoice) {
        if (choice == chosen.value) return
        chosen.value = choice
        if (asksForRows) askForRows()
    }

    private fun askForRows() {
        val query = device.queries.ports(choice.value)
        rows.open(query.text, query.limit)
    }

    /** What the list shows. Null until the ports are here. Before the first page it is what the device's page knows. */
    fun ports(page: DevicePage, pages: List<RowPage>): DevicePorts? {
        if (pages.isEmpty()) return page.ports()
        val rates = (page.rates as? PartState.Shown)?.value ?: PortRates.NONE
        // A row can come again on the next page.
        val rows = pages.flatMap { it.result.rows }.distinctBy { it.text("interface_uid") ?: it }
        return DevicePorts.of(rows, rates, page.isOffline, hasMore = true)
    }

    /** "Ports of core-sw-02" */
    fun title(page: DevicePage): String = "Ports of ${page.name ?: device.title}"

    fun refresh() {
        device.refresh()
        rows.refresh()
    }

    /** Asks again for what failed. The pages that are here stay. */
    fun retry() {
        device.retry(DeviceSection.PORTS)
        rows.retry()
    }

    override fun close() = scope.cancel()

    companion object {
        /** What the numbers of the choices do not say: "2 ports are down, 2 have errors. Load now". */
        fun caption(page: DevicePage, formats: Formats, now: Instant): String? {
            val ports = page.ports() ?: return null
            return listOfNotNull(if (ports.hasMore) ports.title else ports.faults, page.portsState(formats, now))
                .joinToString(". ").ifEmpty { null }
        }

        /** What stands in place of the [ports] of the [choice], when none is there and none is on its way. */
        fun emptyText(ports: DevicePorts, choice: PortChoice, rows: PagedState<RowPage>): String? {
            // Only the server knows this about a device with more ports than the app knows.
            val isKnown = !ports.hasMore || rows.pages.isNotEmpty()
            val isAll = rows.loading == null && rows.failure == null && !rows.hasMore
            return ports.emptyText(choice).takeIf { isKnown && isAll && ports.groups(choice).isEmpty() }
        }
    }
}
