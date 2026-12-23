package com.serviceradar.mobile.platform

import android.app.Activity
import android.app.PictureInPictureParams
import android.content.pm.PackageManager
import android.os.Build
import android.util.Rational
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf

val LocalPictureInPicture = staticCompositionLocalOf<PictureInPicture> { error("only an activity has it") }

/** Shows the app as a small picture over other apps when the user leaves it. */
class PictureInPicture(private val activity: Activity) {
    private val isPossible = activity.packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)

    /** Whether there is a picture that is worth it. */
    private var isOffered = false

    /** Only the picture has a place on the screen then. */
    var isActive by mutableStateOf(activity.isInPictureInPictureMode)

    fun offer(isOffered: Boolean) {
        if (!isPossible || this.isOffered == isOffered) return
        this.isOffered = isOffered
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            activity.setPictureInPictureParams(shape().setAutoEnterEnabled(isOffered).build())
        }
    }

    /** Later versions of Android do it by themselves. */
    fun userLeaves() {
        if (isOffered && Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            activity.enterPictureInPictureMode(shape().build())
        }
    }

    private fun shape() = PictureInPictureParams.Builder().setAspectRatio(Rational(16, 9))
}
