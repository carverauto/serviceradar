package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.screens.PortsScreen
import com.serviceradar.mobile.dashboards.PagedState
import com.serviceradar.mobile.explore.RowPage
import com.serviceradar.mobile.explore.device.DevicePorts
import com.serviceradar.mobile.explore.device.PortChoice
import com.serviceradar.mobile.explore.device.PortRates
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class PortsScreenTest {
    /** The page is drawn once before it asks the server for the ports of the choice. */
    @Test
    fun saysThatNoPortIsUpOnlyWhenItKnowsAllPorts() {
        fun textWithoutAnAnswer(hasMore: Boolean): String? {
            val ports = DevicePorts.of(emptyList(), PortRates.NONE, isOffline = false, hasMore = hasMore)
            return PortsScreen.emptyText(ports, PortChoice.UP, PagedState<RowPage>())
        }
        assertEquals("No port is up.", textWithoutAnAnswer(hasMore = false))
        assertNull(textWithoutAnAnswer(hasMore = true))
    }
}
