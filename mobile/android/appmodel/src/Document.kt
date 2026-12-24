package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.ApiException
import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.NoSuchFileException
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardCopyOption.REPLACE_EXISTING
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/** A small piece of stored data that is read and replaced as a whole. */
interface Document {
    /** Returns null when there is none. */
    suspend fun read(): ByteArray?

    /** Returns only when [bytes] would survive a restart of the app. */
    suspend fun write(bytes: ByteArray)

    suspend fun delete()
}

/** Keeps a document in [file]. After a crash the file holds the old or the new bytes, never a mix. */
class FileDocument(file: File, private val io: CoroutineDispatcher) : Document {
    private val path = file.toPath()
    private val next = path.resolveSibling("${path.fileName}.new")
    private val mutex = Mutex()

    override suspend fun read(): ByteArray? = onFile {
        try {
            Files.readAllBytes(path)
        } catch (_: NoSuchFileException) {
            null
        }
    }

    override suspend fun write(bytes: ByteArray) = onFile<Unit> {
        Files.createDirectories(path.parent)
        FileOutputStream(next.toFile()).use {
            it.write(bytes)
            it.fd.sync()
        }
        Files.move(next, path, ATOMIC_MOVE, REPLACE_EXISTING)
    }

    override suspend fun delete() = onFile<Unit> {
        Files.deleteIfExists(next)
        Files.deleteIfExists(path)
    }

    private suspend fun <T> onFile(block: () -> T): T = mutex.withLock { withContext(io) { block() } }
}

/** Reports every failure of [block] as [ApiException.StorageUnavailable]. */
internal suspend fun <T> stored(block: suspend () -> T): T = try {
    block()
} catch (e: Exception) {
    currentCoroutineContext().ensureActive()
    throw ApiException.StorageUnavailable(e)
}
