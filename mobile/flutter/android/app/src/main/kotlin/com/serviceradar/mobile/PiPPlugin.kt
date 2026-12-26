package com.serviceradar.mobile

import android.app.PictureInPictureParams
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Rational
import androidx.lifecycle.Lifecycle
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Bridges `com.serviceradar.mobile/pip` to Android Picture-in-Picture
 * (`PictureInPictureParams`, auto-enter on user leave hint, and explicit
 * restored vs. dismissed-to-background exit callbacks).
 */
class PiPPlugin(
    private val activity: FlutterFragmentActivity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, CHANNEL_NAME).apply {
        setMethodCallHandler(this@PiPPlugin)
    }
    private val mainHandler = Handler(Looper.getMainLooper())

    private var autoEnterAllowed = false
    private var aspectWidth = 16
    private var aspectHeight = 9
    private var inPipMode = false
    private var pendingPipExit = false
    private var pendingExitTimeoutRunnable: Runnable? = null

    fun isSupported(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return false
        return activity.packageManager.hasSystemFeature(
            PackageManager.FEATURE_PICTURE_IN_PICTURE,
        )
    }

    fun shouldAutoEnterOnUserLeave(): Boolean =
        isSupported() && autoEnterAllowed && !inPipMode

    fun enterPiP(width: Int = aspectWidth, height: Int = aspectHeight): Boolean {
        if (!isSupported()) return false
        updateAspectRatio(width, height)
        val params = buildParams() ?: return false
        return try {
            activity.enterPictureInPictureMode(params)
        } catch (_: IllegalStateException) {
            false
        } catch (_: IllegalArgumentException) {
            false
        }
    }

    fun onUserLeaveHint() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S && shouldAutoEnterOnUserLeave()) {
            enterPiP()
        }
    }

    fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean) {
        if (isInPictureInPictureMode) {
            cancelPendingExitTimeout()
            pendingPipExit = false
            inPipMode = true
            channel.invokeMethod(
                "onPipEvent",
                mapOf("event" to "active", "inPipWindow" to true),
            )
            return
        }

        inPipMode = false
        if (activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
            cancelPendingExitTimeout()
            pendingPipExit = false
            emitEvent("restored")
        } else {
            pendingPipExit = true
            schedulePendingExitFallback()
        }
    }

    fun onActivityResumed() {
        if (!pendingPipExit) return
        pendingPipExit = false
        cancelPendingExitTimeout()
        emitEvent("restored")
    }

    fun onActivityStopped() {
        if (!pendingPipExit) return
        pendingPipExit = false
        cancelPendingExitTimeout()
        emitEvent("stopped")
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isSupported" -> result.success(isSupported())
            "enterPiP" -> {
                val args = call.arguments as? Map<*, *>
                val width = (args?.get("aspectRatioWidth") as? Number)?.toInt() ?: aspectWidth
                val height = (args?.get("aspectRatioHeight") as? Number)?.toInt() ?: aspectHeight
                result.success(enterPiP(width, height))
            }
            "updatePiPState" -> {
                val args = call.arguments as? Map<*, *>
                autoEnterAllowed = (args?.get("autoEnterAllowed") as? Boolean) ?: false
                val width = (args?.get("aspectRatioWidth") as? Number)?.toInt() ?: aspectWidth
                val height = (args?.get("aspectRatioHeight") as? Number)?.toInt() ?: aspectHeight
                updateAspectRatio(width, height)
                syncPictureInPictureParams()
                result.success(null)
            }
            "exitPiP" -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N && activity.isInPictureInPictureMode) {
                    activity.moveTaskToBack(false)
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    fun dispose() {
        cancelPendingExitTimeout()
        channel.setMethodCallHandler(null)
    }

    private fun updateAspectRatio(width: Int, height: Int) {
        if (width > 0 && height > 0) {
            aspectWidth = width
            aspectHeight = height
        }
    }

    private fun syncPictureInPictureParams() {
        if (!isSupported()) return
        val params = buildParams() ?: return
        try {
            activity.setPictureInPictureParams(params)
        } catch (_: IllegalStateException) {
            // Activity not yet attached / resuming.
        } catch (_: IllegalArgumentException) {
            // Ignore invalid aspect ratio edge cases.
        }
    }

    private fun buildParams(): PictureInPictureParams? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return null
        val builder = PictureInPictureParams.Builder()
            .setAspectRatio(clampedRational(aspectWidth, aspectHeight))
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setAutoEnterEnabled(autoEnterAllowed)
            builder.setSeamlessResizeEnabled(true)
        }
        return builder.build()
    }

    private fun clampedRational(width: Int, height: Int): Rational {
        val safeW = width.coerceAtLeast(1)
        val safeH = height.coerceAtLeast(1)
        val ratio = safeW.toDouble() / safeH.toDouble()
        return when {
            ratio > MAX_ASPECT_RATIO -> Rational(239, 100)
            ratio < MIN_ASPECT_RATIO -> Rational(100, 239)
            else -> Rational(safeW, safeH)
        }
    }

    private fun schedulePendingExitFallback() {
        cancelPendingExitTimeout()
        val runnable = Runnable {
            if (!pendingPipExit) return@Runnable
            pendingPipExit = false
            val eventName =
                if (activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) {
                    "restored"
                } else {
                    "stopped"
                }
            emitEvent(eventName)
        }
        pendingExitTimeoutRunnable = runnable
        mainHandler.postDelayed(runnable, EXIT_CLASSIFICATION_DELAY_MS)
    }

    private fun cancelPendingExitTimeout() {
        pendingExitTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        pendingExitTimeoutRunnable = null
    }

    private fun emitEvent(event: String) {
        channel.invokeMethod(
            "onPipEvent",
            mapOf("event" to event, "inPipWindow" to false),
        )
    }

    companion object {
        const val CHANNEL_NAME = "com.serviceradar.mobile/pip"
        private const val MIN_ASPECT_RATIO = 1.0 / 2.39
        private const val MAX_ASPECT_RATIO = 2.39
        private const val EXIT_CLASSIFICATION_DELAY_MS = 350L
    }
}
