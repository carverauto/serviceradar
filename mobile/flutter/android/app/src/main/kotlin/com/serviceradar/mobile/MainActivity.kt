package com.serviceradar.mobile

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.net.ConnectivityManager
import android.net.Uri
import android.os.Build
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    private var pipPlugin: PiPPlugin? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        MethodChannel(messenger, NETWORK_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isMetered" -> {
                        val manager =
                            getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                        result.success(manager?.isActiveNetworkMetered ?: false)
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(messenger, PLATFORM_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "openExternalUrl" -> {
                        val rawUrl = call.argument<String>("url")
                        result.success(openExternalHttpsUrl(rawUrl))
                    }
                    else -> result.notImplemented()
                }
            }

        pipPlugin?.dispose()
        pipPlugin = PiPPlugin(this, messenger)
    }

    override fun onUserLeaveHint() {
        super.onUserLeaveHint()
        pipPlugin?.onUserLeaveHint()
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        pipPlugin?.onPictureInPictureModeChanged(isInPictureInPictureMode)
    }

    override fun onResume() {
        super.onResume()
        pipPlugin?.onActivityResumed()
    }

    override fun onStop() {
        super.onStop()
        pipPlugin?.onActivityStopped()
    }

    override fun onDestroy() {
        pipPlugin?.dispose()
        pipPlugin = null
        super.onDestroy()
    }

    private fun openExternalHttpsUrl(rawUrl: String?): Boolean {
        val parsed = rawUrl?.let { Uri.parse(it) } ?: return false
        if (!parsed.scheme.equals("https", ignoreCase = true) || parsed.host.isNullOrEmpty()) {
            return false
        }
        val intent = Intent(Intent.ACTION_VIEW, parsed).apply {
            addCategory(Intent.CATEGORY_BROWSABLE)
        }
        return try {
            startActivity(intent)
            true
        } catch (_: ActivityNotFoundException) {
            false
        }
    }

    companion object {
        private const val NETWORK_CHANNEL = "com.serviceradar.mobile/network"
        private const val PLATFORM_CHANNEL = "com.serviceradar.mobile/platform"
    }
}
