package com.serviceradar.mobile.appmodel

import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import javax.crypto.SecretKey
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext

/** Everything the app keeps on the phone. Each installation has its own tokens and cache. */
interface AppStorage {
    val registry: Document
    val pendingSignIn: Document

    fun tokens(id: UUID): Document

    /** The same one for each call, so that a save that is under way ends before a delete. */
    fun savedQueries(id: UUID): Document

    suspend fun deleteCache(id: UUID)

    suspend fun deleteEverything()
}

/** Keeps it below [root], which must not be part of a backup. [key] encrypts all secrets. */
class FileStorage(private val root: File, private val io: CoroutineDispatcher, private val key: () -> SecretKey) :
    AppStorage {
    override val registry: Document = FileDocument(File(root, "installations.json"), io)
    override val pendingSignIn: Document = sealed("pending-sign-in")
    private val queries = ConcurrentHashMap<UUID, Document>()

    override fun tokens(id: UUID): Document = sealed("tokens/$id")

    // Not encrypted by itself: the phone encrypts the app's files, and there is no secret in it.
    override fun savedQueries(id: UUID): Document =
        queries.getOrPut(id) { FileDocument(File(root, "queries/$id.json"), io) }

    /** The only place for cached responses of an installation. They are deleted when its session ends. */
    fun cacheDirectory(id: UUID): File = File(root, "cache/$id")

    override suspend fun deleteCache(id: UUID) = delete(cacheDirectory(id))

    override suspend fun deleteEverything() = delete(root)

    private fun sealed(name: String) = SealedDocument(FileDocument(File(root, name), io), name, io, key)

    private suspend fun delete(directory: File) = withContext(io) {
        if (!directory.deleteRecursively()) throw IOException("could not delete ${directory.name}")
    }
}

/** [files], and the pictures of background maps, which the phone keeps for all installations in a place of its own. */
class MapTileStorage(private val files: AppStorage, private val deleteTiles: suspend () -> Unit) : AppStorage by files {
    override suspend fun deleteCache(id: UUID) {
        val cache = attempt { files.deleteCache(id) }
        val tiles = attempt { deleteTiles() }
        if (cache != null && tiles != null) cache.addSuppressed(tiles)
        (cache ?: tiles)?.let { throw it }
    }

    override suspend fun deleteEverything() {
        deleteTiles()
        files.deleteEverything()
    }

    private suspend fun attempt(block: suspend () -> Unit): Exception? = try {
        block()
        null
    } catch (e: Exception) {
        currentCoroutineContext().ensureActive()
        e
    }
}
