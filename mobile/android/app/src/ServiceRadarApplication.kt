package com.serviceradar.mobile

import android.app.Application
import android.os.Build
import android.provider.Settings
import com.serviceradar.mobile.appmodel.AppLock
import com.serviceradar.mobile.appmodel.AppModel
import com.serviceradar.mobile.appmodel.FileDocument
import com.serviceradar.mobile.appmodel.FileStorage
import com.serviceradar.mobile.appmodel.MapTileStorage
import com.serviceradar.mobile.appmodel.UrlConnectionTransport
import com.serviceradar.mobile.map.MapRequests
import com.serviceradar.mobile.map.deleteMapTiles
import com.serviceradar.mobile.map.routeMapRequests
import com.serviceradar.mobile.platform.KeystoreKey
import com.serviceradar.mobile.platform.PhoneAuthentication
import com.serviceradar.mobile.platform.deviceTime
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.MainScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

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
        val scope = MainScope()
        val setting = FileDocument(File(noBackupFilesDir, "app-lock.json"), Dispatchers.IO)
        val lock = AppLock(setting, scope, ::deviceTime, PhoneAuthentication(this))
        val mapRequests = MapRequests(lock.state, AppLock.State.OPEN)
        scope.launch { mapRequests.endWhenClosed() }
        routeMapRequests(mapRequests)
        val storage =
            MapTileStorage(files) { withContext(Dispatchers.Main) { deleteMapTiles(this@ServiceRadarApplication) } }
        model = AppModel(UrlConnectionTransport(Dispatchers.IO), storage, scope, deviceName, lock)
        model.start()
    }
}
