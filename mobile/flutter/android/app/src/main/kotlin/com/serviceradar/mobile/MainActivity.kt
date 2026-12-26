package com.serviceradar.mobile

import android.content.Context
import android.net.ConnectivityManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NETWORK_CHANNEL)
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
    }

    companion object {
        private const val NETWORK_CHANNEL = "com.serviceradar.mobile/network"
    }
}
