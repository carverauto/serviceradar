package com.serviceradar.mobile.uitests

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

class MapTest {
    @Test
    fun showsASiteAndAllRowsOfAMap() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openDashboards()
        val map = phone.openMap("Site map", MapColor.CRITICAL)
        assertEquals(
            "Map. Links: 6 rows. Backup links: 2 rows. Access points: 66 rows. Sites: 8 rows. Names: 8 rows.",
            map.label,
        )

        phone.tapMiddle(map)
        phone.see("down")
        phone.see("120")
        phone.tap("Open device")
        phone.scrollTo("Switch 1")
        phone.goBack()
        phone.see("Open full dashboard")

        phone.scrollTo("Show as list")
        phone.tap("Show as list")
        phone.scrollTo("Status: up, Ap count: 360")
        phone.tap("Status: up, Ap count: 360")
        phone.see("Open device")
        phone.closeSheet("Open device")
        // A swipe on a list that is closing would keep it open.
        phone.closeSheet("Sites (8)")
        phone.see("Show as list")

        phone.scrollTo("This app cannot show the map layer \"Coverage\"")
    }

    @Test
    fun aFingerScrollsPastTheMapAndBackAndTwoMoveIt() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openDashboards()
        phone.openMap("Site map", MapColor.CRITICAL)
        phone.scrollTo("host08.example.com")
        phone.swipe(from = 0.7, to = 0.2)
        assertNull(phone.findMap())
        repeat(10) { if (phone.find("Open full dashboard") == null) phone.swipe(from = 0.4, to = 0.7) }
        // The map was closed meanwhile, and starts again.
        val map = phone.seeMap(MapColor.CRITICAL)

        phone.moveMap(map)
        assertFalse(phone.shows(MapColor.CRITICAL, map))
        phone.tap("Open full dashboard")
        phone.see("/dashboards/site-map")
    }
}
