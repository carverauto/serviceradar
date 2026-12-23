package com.serviceradar.mobile.dashboards

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.PagedState.Loading
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/** One page of a list. [next] asks for the page after it, and is null on the last page. */
interface ResultPage<out K : Any> {
    val next: K?
}

/**
 * The pages loaded so far. A [failure] is about the newest request; the pages stay valid, except when
 * the installation no longer has the store they came from.
 */
data class PagedState<out P : ResultPage<*>>(
    val pages: List<P> = emptyList(),
    val loading: Loading? = null,
    val failure: ApiException? = null,
    /** The [failure] is about the page after the last one. */
    val lacksMore: Boolean = false,
) {
    enum class Loading {
        /** The first page, which replaces every page there is. */
        FIRST,

        /** The page after the last one. */
        MORE,
    }

    val hasMore: Boolean
        get() = pages.lastOrNull()?.next != null
}

/**
 * A list that grows page by page while the user scrolls.
 *
 * Call it only from the thread that [scope] runs on.
 */
class PagedList<K : Any, P : ResultPage<K>>(private val scope: CoroutineScope) {
    private val current = MutableStateFlow(PagedState<P>())
    private var load: (suspend (K?) -> P)? = null
    private var request: Job? = null
    private var newest = Loading.FIRST

    val state: StateFlow<PagedState<P>> = current.asStateFlow()

    /**
     * Shows another list, for example for a changed query. The old pages are gone at once.
     * [load] gets null for the first page.
     */
    fun open(load: suspend (K?) -> P) {
        this.load = load
        current.value = PagedState()
        start(Loading.FIRST)
    }

    /** Shows nothing until the next [open]. */
    fun clear() {
        request?.cancel()
        load = null
        current.value = PagedState()
    }

    /** Changes the pages that are here, for example after the user changed an entry. */
    fun change(edit: (P) -> P) {
        current.value = current.value.copy(pages = current.value.pages.map(edit))
    }

    /** Starts the same list again. The old pages stay until the new first page is here. */
    fun refresh() {
        if (current.value.loading != Loading.FIRST) start(Loading.FIRST)
    }

    /** Does nothing while a request is under way or when the list is complete. */
    fun loadMore() {
        val state = current.value
        when {
            state.loading != null -> return
            state.pages.isEmpty() -> start(Loading.FIRST)
            state.hasMore -> start(Loading.MORE)
        }
    }

    /** Repeats the request that failed. */
    fun retry() {
        if (current.value.failure != null) start(if (current.value.pages.isEmpty()) Loading.FIRST else newest)
    }

    private fun start(loading: Loading) {
        val load = load ?: return
        request?.cancel()
        newest = loading
        current.value = PagedState(current.value.pages, loading)
        val cursor = if (loading == Loading.FIRST) null else current.value.pages.lastOrNull()?.next
        request =
            scope.launch {
                val answer = attempt { load(cursor) }
                // The answer can arrive although the request was cancelled.
                ensureActive()
                val shown = current.value.pages
                current.value =
                    answer.fold(
                        onSuccess = { PagedState(if (loading == Loading.FIRST) listOf(it) else shown + it) },
                        onFailure = {
                            val failure = it as ApiException
                            val pages = if (failure.needsStarRocks) emptyList() else shown
                            PagedState(pages, failure = failure, lacksMore = loading == Loading.MORE)
                        },
                    )
            }
    }
}

/** Catches only [ApiException], so a failure of the result always is one. */
suspend fun <T> attempt(call: suspend () -> T): Result<T> = try {
    Result.success(call())
} catch (e: ApiException) {
    Result.failure(e)
}
