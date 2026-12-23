package com.serviceradar.mobile.uitests

import android.app.Activity
import android.app.Instrumentation
import android.content.Intent
import java.util.concurrent.CopyOnWriteArrayList
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AboutTest {
    @Test
    fun linksToTheMakerBeforeAndAfterTheSignIn() {
        val phone = Phone().reset()
        assertEquals(listOf(PRIVACY, SUPPORT), pagesOpened(phone, "Privacy policy", "Support"))
        phone.tap("Address of your installation")
        phone.waitUntil("the keyboard", phone.screen::hasKeyboard)
        phone.see("Address of your installation")
        phone.see("Connect")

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
        phone.scrollTo("Privacy policy")
        val link = phone.see("Privacy policy")
        phone.find("Connect")?.let { assertTrue(link.bounds.top >= it.bounds.bottom) }
        phone.scrollTo("Support")
    }

    /** The addresses that the app gives to the browser for these [links]. None of them opens. */
    private fun pagesOpened(phone: Phone, vararg links: String): List<String> {
        val browser = Browser()
        UiTests.running.addMonitor(browser)
        try {
            links.forEachIndexed { index, link ->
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
        const val PRIVACY = "https://serviceradar.cloud/privacy"
        const val TERMS = "https://serviceradar.cloud/tos"
        const val SUPPORT = "https://serviceradar.cloud/company/support"
    }
}
