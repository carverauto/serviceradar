package com.serviceradar.mobile.platform

import android.content.Context
import com.serviceradar.mobile.appmodel.AppStorage
import com.serviceradar.mobile.map.deleteMapTiles
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Everything in [files], and the map tiles, which MapLibre keeps in a file of its own. */
class PhoneStorage(private val context: Context, private val files: AppStorage) : AppStorage by files {
    override suspend fun deleteCache(id: UUID) {
        files.deleteCache(id)
        deleteTiles()
    }

    override suspend fun deleteEverything() {
        files.deleteEverything()
        deleteTiles()
    }

    private suspend fun deleteTiles() = withContext(Dispatchers.Main) { deleteMapTiles(context) }
}
