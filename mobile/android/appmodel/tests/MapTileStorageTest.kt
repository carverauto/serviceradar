package com.serviceradar.mobile.appmodel

import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class MapTileStorageTest {
    @Test
    fun theMapTilesAreDeletedAlthoughTheCacheStays() = runTest {
        val files = MemoryStorage().apply { isReadOnly = true }
        var tileDeletions = 0
        val storage = MapTileStorage(files) { tileDeletions++ }
        val failure = runCatching { storage.deleteCache(UUID.randomUUID()) }.exceptionOrNull()
        assertTrue("$failure", failure is IOException)
        assertEquals(1, tileDeletions)
    }
}
