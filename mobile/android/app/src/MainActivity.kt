package com.serviceradar.mobile

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import com.serviceradar.mobile.platform.hideFromRecents
import com.serviceradar.mobile.platform.openInBrowser
import com.serviceradar.mobile.ui.AppScreen
import com.serviceradar.mobile.ui.Locked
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
            val lockDelay by model.lock.delay.collectAsState()
            LaunchedEffect(lockDelay) { hideFromRecents(lockDelay != null) }
            ServiceRadarTheme { Locked(model.lock) { AppScreen(model) } }
        }
    }

    override fun onStart() {
        started++
        // Before anything on the screen starts to load again.
        model.lock.returned()
        super.onStart()
    }

    override fun onStop() {
        super.onStop()
        started--
        // A turned phone still shows the app, and so does an activity below this one.
        if (started == 0 && !isChangingConfigurations) model.leftScreen()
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

    private companion object {
        /** Android can put a second activity on top of the first, and starts one before it stops the other. */
        var started = 0
    }
}
