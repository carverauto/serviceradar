package com.serviceradar.mobile.appmodel

import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/** The [Registry] in use, which is always the stored one. */
class SavedInstallations(private val document: Document) {
    private val mutex = Mutex()
    private val current = MutableStateFlow<Registry?>(null)

    /** Null until [load] has succeeded. */
    val registry: StateFlow<Registry?> = current.asStateFlow()

    /** @throws UnreadableRegistryException when there is a list that cannot be understood. */
    suspend fun load(): Registry = mutex.withLock {
        current.value
            ?: (stored { document.read() }?.let(Registry::decode) ?: Registry()).also { current.value = it }
    }

    /** Stores the result of [change], also when the caller goes away. A failure changes nothing. */
    suspend fun update(change: (Registry) -> Registry): Registry {
        val changed =
            withContext(NonCancellable) {
                mutex.withLock {
                    val next = change(checkNotNull(current.value) { "not loaded" })
                    if (next != current.value) stored { document.write(next.encode()) }
                    current.value = next
                    next
                }
            }
        // The block above does not notice that the caller was cancelled.
        currentCoroutineContext().ensureActive()
        return changed
    }
}
