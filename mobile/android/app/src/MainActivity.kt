package com.serviceradar.mobile

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import com.serviceradar.mobile.platform.openInBrowser
import com.serviceradar.mobile.ui.AppScreen
import com.serviceradar.mobile.ui.ServiceRadarTheme

class MainActivity : ComponentActivity() {
    private val model
        get() = (application as ServiceRadarApplication).model

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            val page by model.browserPage.collectAsState()
            LaunchedEffect(page) { page?.let(::showSignInPage) }
            ServiceRadarTheme { AppScreen(model) }
        }
    }

    override fun onResume() {
        super.onResume()
        // When the browser had an answer, RedirectActivity has already passed it on.
        model.browserClosed()
        model.refresh()
    }

    override fun onTopResumedActivityChanged(isTopResumedActivity: Boolean) {
        super.onTopResumedActivityChanged(isTopResumedActivity)
        // On a split screen the app stays resumed next to the browser.
        if (isTopResumedActivity) model.browserClosed()
    }

    private fun showSignInPage(page: String) {
        model.browserOpened()
        if (!openInBrowser(page)) model.browserMissing()
    }
}
