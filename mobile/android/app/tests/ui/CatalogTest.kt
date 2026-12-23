package com.serviceradar.mobile.uitests

import org.junit.Test

class CatalogTest {
    @Test
    fun browsesTheFoldersAndBack() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openDashboards()
        // From the second page.
        phone.scrollTo("WAN links")
        phone.swipe(from = 0.3, to = 0.8)

        phone.tap("SITE01")
        phone.see("Access switches")
        phone.tap("Closet A")
        phone.tap("Closet template")
        phone.see("42")
        phone.goBack()

        // The names of the folders above lead back to them.
        phone.tap("SITE01")
        phone.see("Access switches")
        phone.goBack()
        phone.see("Network map")
    }

    @Test
    fun findsAndOpensADashboard() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openTab("Explore")
        phone.tap("Search dashboards")
        phone.write("nothing like this")
        phone.see("Nothing was found for \"nothing like this\".")
        phone.write("closet")
        phone.see("Closet A")
        phone.tap("Closet template")
        phone.see("42")
    }

    @Test
    fun keepsAFavorite() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openDashboards()
        phone.tap("Favorite Network map")
        phone.see("Remove favorite Network map")

        // Signing in again asks the server. A favorite stands on the first page.
        phone.openTab("Home")
        phone.openAccountMenu("Sign out")
        phone.signIn()
        phone.openTab("Explore")
        phone.see("Remove favorite Network map")
    }

    @Test
    fun opensAPackageDashboardInTheBrowser() {
        val phone = Phone().reset()
        phone.signInFromStart()
        phone.openDashboards()
        phone.tap("Network map")
        phone.see("/dashboard/network-map")
    }
}
