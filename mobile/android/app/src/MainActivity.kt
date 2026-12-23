package com.serviceradar.mobile

import android.content.res.Configuration
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.lifecycle.Lifecycle
import com.serviceradar.mobile.platform.LocalPictureInPicture
import com.serviceradar.mobile.platform.PictureInPicture
import com.serviceradar.mobile.platform.hideFromRecents
import com.serviceradar.mobile.platform.openInBrowser
import com.serviceradar.mobile.ui.AppScreen
import com.serviceradar.mobile.ui.Locked
import com.serviceradar.mobile.ui.ServiceRadarTheme

class MainActivity : ComponentActivity() {
    private val model
        get() = (application as ServiceRadarApplication).model
    private val pictureInPicture by lazy { PictureInPicture(this) }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent {
            val page by model.browserPage.collectAsState()
            LaunchedEffect(page) { page?.let(::showSignInPage) }
            val lockDelay by model.lock.delay.collectAsState()
            LaunchedEffect(lockDelay) { hideFromRecents(lockDelay != null) }
            CompositionLocalProvider(LocalPictureInPicture provides pictureInPicture) {
                ServiceRadarTheme { Locked(model.lock) { AppScreen(model) } }
            }
        }
    }

    override fun onStart() {
        started++
        // Before anything on the screen starts to load again. A small picture does not bring the user back.
        if (!isInPictureInPictureMode) model.lock.returned()
        super.onStart()
    }

    override fun onStop() {
        super.onStop()
        started--
        // A turned phone still shows the app, and so does an activity below this one.
        if (started == 0 && !isChangingConfigurations) model.leftScreen()
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        pictureInPicture.userLeaves()
    }

    /** For the lock the user is away while only the small picture is there, although Android does not stop the app. */
    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        pictureInPicture.isActive = isInPictureInPictureMode
        if (isInPictureInPictureMode) {
            model.leftScreen()
        } else if (lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
            // The picture was opened, not closed.
            model.lock.returned()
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

    private companion object {
        /** Android can put a second activity on top of the first, and starts one before it stops the other. */
        var started = 0
    }
}
