package com.serviceradar.mobile.appmodel

import java.io.IOException
import java.util.UUID
import kotlinx.coroutines.delay

/** Storage that outlives an [AppModel], as files outlive the app's process. */
class MemoryStorage : AppStorage {
    /** While this is set, nothing can be written or deleted. */
    var isReadOnly = false

    /** While this is set, the saved queries cannot be deleted. */
    var areQueriesStuck = false

    /** How long every call takes. */
    var callMillis = CALL_MILLIS

    /** While this is set, the Keystore does not open the tokens. */
    var isLocked = false

    /** While this is set, the setting of the app lock cannot be read. */
    var isLockUnreadable = false

    private val documents = mutableMapOf<String, ByteArray>()
    val cached = mutableSetOf<UUID>()

    /** Everything that is stored, in the clear. */
    val texts: Map<String, String>
        get() = documents.mapValues { (_, bytes) -> bytes.decodeToString() }

    override val registry: Document = MemoryDocument("registry")
    override val pendingSignIn: Document = MemoryDocument("pending")
    val lock: Document = MemoryDocument("lock")

    override fun tokens(id: UUID): Document = MemoryDocument("tokens/$id")

    override fun savedQueries(id: UUID): Document = MemoryDocument("queries/$id")

    override suspend fun deleteCache(id: UUID) {
        change { cached -= id }
    }

    override suspend fun deleteEverything() = change {
        documents.clear()
        cached.clear()
    }

    private suspend fun change(block: () -> Unit) {
        delay(callMillis)
        if (isReadOnly) throw IOException("read-only")
        block()
    }

    private inner class MemoryDocument(private val name: String) : Document {
        override suspend fun read(): ByteArray? {
            delay(callMillis)
            if (isLocked && name.startsWith("tokens/")) throw IOException("locked")
            if (isLockUnreadable && name == "lock") throw IOException("unreadable")
            return documents[name]
        }

        override suspend fun write(bytes: ByteArray) = change { documents[name] = bytes }

        override suspend fun delete() = change {
            if (areQueriesStuck && name.startsWith("queries/")) throw IOException("queries")
            documents.remove(name)
        }
    }

    companion object {
        const val CALL_MILLIS = 4L
    }
}
