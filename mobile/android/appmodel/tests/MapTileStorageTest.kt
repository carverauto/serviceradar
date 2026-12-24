package com.serviceradar.mobile.appmodel

import java.util.UUID
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class MapTileStorageTest {
    @Test
    fun theMapTilesAreDeletedAlthoughTheCacheStays() = runTest {
        val files =
            object : AppStorage by MemoryStorage() {
                override suspend fun deleteCache(id: UUID) = throw SecurityException("denied")
            }
        var tileDeletions = 0
        val storage = MapTileStorage(files) { tileDeletions++ }
        val failure = runCatching { storage.deleteCache(UUID.randomUUID()) }.exceptionOrNull()
        assertTrue("$failure", failure is SecurityException)
        assertEquals(1, tileDeletions)
    }
}
