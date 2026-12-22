package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.explore.SavedQueries
import com.serviceradar.mobile.explore.SavedQuery
import com.serviceradar.mobile.explore.UnreadableQueriesException
import java.time.Clock
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** The queries that the signed-in [user] keeps on this phone. The server never gets them. */
class SavedQueryList internal constructor(
    private val document: Document,
    private val user: String,
    private val scope: CoroutineScope,
    private val clock: Clock,
) {
    /** [queries] is null until they are read, and stays null when that is not possible. */
    data class State(
        val queries: List<SavedQuery>? = null,
        val isUnreadable: Boolean = false,
        /** Why the last change was not stored. */
        val notSaved: NotSaved? = null,
    ) {
        /** The query that a new one with this [name] would replace. */
        fun named(name: String): SavedQuery? = queries?.find { it.name == name }
    }

    enum class NotSaved {
        FULL,

        /** What is stored cannot be read, and another save would delete it. */
        UNREADABLE,
        STORAGE,
    }

    private val current = MutableStateFlow(State())
    val state: StateFlow<State> = current.asStateFlow()

    /** What the file holds, also of other users. */
    private var known: SavedQueries? = null
    private val mutex = Mutex()

    /** Reads them, unless they are here. */
    fun load() = onDocument { read() }

    /** Replaces the query with the same [name]. */
    fun save(name: String, text: String) = change { queries ->
        if (queries.hasRoom(user, name)) {
            queries.add(user, SavedQuery(UUID.randomUUID(), name, text, clock.instant()))
        } else {
            null
        }
    }

    fun rename(id: UUID, name: String) = change { it.rename(user, id, name) }

    fun delete(id: UUID) = change { it.remove(user, id) }

    /** The way out when they cannot be read. */
    fun deleteAll() = onDocument {
        stored { document.delete() }
        show(SavedQueries())
    }

    fun dismissNotSaved() = current.update { it.copy(notSaved = null) }

    /** [edit] returns null when there is no room. */
    private fun change(edit: (SavedQueries) -> SavedQueries?) = onDocument {
        val before = read()
        val after = before?.let(edit)
        when {
            before == null -> current.update { it.copy(notSaved = NotSaved.UNREADABLE) }

            after == null -> current.update { it.copy(notSaved = NotSaved.FULL) }

            else -> {
                stored { document.write(after.encode()) }
                show(after)
            }
        }
    }

    private suspend fun read(): SavedQueries? {
        known?.let { return it }
        try {
            val queries = stored { document.read() }?.let(SavedQueries::decode) ?: SavedQueries()
            show(queries)
        } catch (_: ApiException.StorageUnavailable) {
            current.update { it.copy(isUnreadable = true) }
        } catch (_: UnreadableQueriesException) {
            current.update { it.copy(isUnreadable = true) }
        }
        return known
    }

    private fun show(queries: SavedQueries) {
        known = queries
        current.value = State(queries.of(user))
    }

    private fun onDocument(block: suspend () -> Unit) {
        scope.launch {
            mutex.withLock {
                try {
                    block()
                } catch (_: ApiException.StorageUnavailable) {
                    current.update { it.copy(notSaved = NotSaved.STORAGE) }
                }
            }
        }
    }
}
