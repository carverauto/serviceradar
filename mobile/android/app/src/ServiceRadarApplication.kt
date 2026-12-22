package com.serviceradar.mobile

import android.app.Application
import android.os.Build
import android.provider.Settings
import com.serviceradar.mobile.appmodel.AppModel
import com.serviceradar.mobile.appmodel.FileStorage
import com.serviceradar.mobile.appmodel.UrlConnectionTransport
import com.serviceradar.mobile.platform.KeystoreKey
import com.serviceradar.mobile.platform.PhoneStorage
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.MainScope

/** Holds the [AppModel], which outlives every screen. */
class ServiceRadarApplication : Application() {
    lateinit var model: AppModel
        private set

    override fun onCreate() {
        super.onCreate()
        val key = KeystoreKey("com.serviceradar.mobile.storage")
        // The system leaves this directory out of every backup and transfer.
        val files = FileStorage(File(noBackupFilesDir, "installations"), Dispatchers.IO, key::getOrCreate)
        val deviceName = Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME) ?: Build.MODEL
        model = AppModel(UrlConnectionTransport(Dispatchers.IO), PhoneStorage(this, files), MainScope(), deviceName)
        model.start()
    }
}
