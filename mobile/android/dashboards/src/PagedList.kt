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

/** The pages loaded so far. A [failure] is about the newest request; the pages stay valid. */
data class PagedState<out P : ResultPage<*>>(
    val pages: List<P> = emptyList(),
    val loading: Loading? = null,
    val failure: ApiException? = null,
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
        if (current.value.failure != null) start(newest)
    }

    private fun start(loading: Loading) {
        val load = load ?: return
        request?.cancel()
        newest = loading
        val shown = current.value.pages
        current.value = PagedState(shown, loading)
        val kept = if (loading == Loading.FIRST) emptyList() else shown
        request =
            scope.launch {
                val answer = attempt { load(kept.lastOrNull()?.next) }
                // The answer can arrive although the request was cancelled.
                ensureActive()
                current.value =
                    answer.fold(
                        onSuccess = { PagedState(kept + it) },
                        onFailure = { PagedState(shown, failure = it as ApiException) },
                    )
            }
    }
}

/** Catches only [ApiException], so a failure of the result always is one. */
internal suspend fun <T> attempt(call: suspend () -> T): Result<T> = try {
    Result.success(call())
} catch (e: ApiException) {
    Result.failure(e)
}
