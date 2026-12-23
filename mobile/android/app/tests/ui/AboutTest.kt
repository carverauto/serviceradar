package com.serviceradar.mobile.uitests

import android.app.Activity
import android.app.Instrumentation
import android.content.Intent
import android.view.accessibility.AccessibilityNodeInfo
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AboutTest {
    @Test
    fun linksToTheMakerBeforeAndAfterTheSignIn() {
        val phone = Phone().reset()
        assertEquals(listOf(PRIVACY, SUPPORT), pagesOpened(phone, "Privacy policy", "Support"))
        phone.tap(ADDRESS)
        phone.waitUntil("the address and the button above the keyboard") {
            isAboveKeyboard(phone.find(ADDRESS)) && isAboveKeyboard(phone.find("Connect"))
        }

        phone.signInFromStart()
        phone.openAccountMenu("About ServiceRadar")
        phone.seePart("Version ")
        assertEquals(
            listOf(PRIVACY, TERMS, SUPPORT),
            pagesOpened(phone, "Privacy policy", "Terms of service", "Support"),
        )
        phone.tap("Back")
        phone.seeTabs()
    }

    /** There the first screen is longer than the phone. */
    @Test
    fun keepsTheLinksBelowTheButtonInTheLargestText() {
        val phone = Phone(Look.LARGEST_TEXT).reset()
        phone.scrollTo("Connect")
        for (title in listOf("Privacy policy", "Support")) {
            phone.scrollTo(title)
            val link = phone.see(title)
            val connect = phone.see("Connect")
            assertTrue("$title is not below Connect", link.bounds.top >= connect.bounds.bottom)
        }
    }

    /** One that is partly hidden ends exactly where the keyboard begins. */
    private fun isAboveKeyboard(item: Item?): Boolean {
        val top = UiTests.running.keyboardTop()
        return item != null && top != null && item.bounds.bottom < top
    }

    /** The addresses that the app gives to the browser for these [links], as it tells a screen reader. None opens. */
    private fun pagesOpened(phone: Phone, vararg links: String): List<String> {
        val browser = Browser()
        UiTests.running.addMonitor(browser)
        try {
            links.forEachIndexed { index, link ->
                val button = generateSequence(phone.see(link).node) { it.parent }.first { it.isClickable }
                val click = button.actionList.first { it.id == AccessibilityNodeInfo.ACTION_CLICK }
                assertEquals("Open in browser", click.label)
                phone.tap(link)
                phone.waitUntil("a page for $link") { browser.pages.size > index }
            }
        } finally {
            UiTests.running.removeMonitor(browser)
        }
        return browser.pages
    }

    /** Takes every page in place of the browser. */
    private class Browser : Instrumentation.ActivityMonitor() {
        val pages = CopyOnWriteArrayList<String>()

        override fun onStartActivity(intent: Intent): Instrumentation.ActivityResult? {
            if (intent.action != Intent.ACTION_VIEW) return null
            pages += intent.dataString.orEmpty()
            return Instrumentation.ActivityResult(Activity.RESULT_CANCELED, null)
        }
    }

    private companion object {
        const val ADDRESS = "Address of your installation"
        const val PRIVACY = "https://serviceradar.cloud/privacy"
        const val TERMS = "https://serviceradar.cloud/tos"
        const val SUPPORT = "https://serviceradar.cloud/company/support"
    }
}
