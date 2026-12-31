package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.screens.Home
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.appmodel.screens.Services
import com.serviceradar.mobile.appmodel.screens.child
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.Bootstrap
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.core.SignInAttempt
import com.serviceradar.mobile.core.SignInException
import com.serviceradar.mobile.core.TokenStore
import com.serviceradar.mobile.core.bootstrap
import java.time.Clock
import java.util.UUID
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * Decides what the app shows. Views read the flows and call the methods.
 *
 * All calls and [scope] use one thread. Only large answers are read on [decoding]. At most one
 * piece of [work] may change the screen, and the next one cancels it, so a late answer never
 * reaches the screen. No piece starts and no request is sent while the app is locked: they wait, also
 * with a browser answer.
 */
class AppModel(
    transport: HttpTransport,
    private val storage: AppStorage,
    private val scope: CoroutineScope,
    private val deviceName: String,
    val lock: AppLock,
    private val clock: Clock = Clock.systemUTC(),
    private val decoding: CoroutineDispatcher = Dispatchers.Default,
) {
    private val saved = SavedInstallations(storage.registry)

    /** An answer that is on its way still arrives while the app is locked, because it may hold new tokens. */
    private val lockedTransport =
        HttpTransport { request ->
            lock.awaitOpen()
            transport.send(request)
        }
    private val connections = Connections(lockedTransport, storage, scope, clock, ::tokensFor)
    private val shown = MutableStateFlow<AppState>(AppState.Starting)
    private val beingRemoved = MutableStateFlow(emptySet<UUID>())
    private val stillSaved = MutableStateFlow<Installation?>(null)
    private val page = MutableStateFlow<String?>(null)

    val state: StateFlow<AppState> = shown.asStateFlow()

    /** Null while the app starts, or when the list cannot be read. */
    val registry: StateFlow<Registry?> = saved.registry

    /** Installations that are being signed out and deleted. */
    val removing: StateFlow<Set<UUID>> = beingRemoved.asStateFlow()

    /** Still in the list, because something of it could not be deleted. */
    val notRemoved: StateFlow<Installation?> = stillSaved.asStateFlow()

    /** The page to open in the browser. The app calls [browserOpened] first, so that it opens once. */
    val browserPage: StateFlow<String?> = page.asStateFlow()

    private var work: Job? = null

    /** The [work] that asks the server again what the user may do, while it is under way. */
    private var refreshing: Job? = null
    private var isStarted = false
    private var pending: PendingSignIn? = null
    private var isBrowserOpen = false
    private var retryRestores = false
    private var canResumeProvisional = false

    /** Sign-ins whose code the server is checking. They go on when the user opens another installation. */
    private val exchanges = mutableMapOf<UUID, Deferred<Result<Unit>>>()

    /** A browser answer that arrived before the app had read what it belongs to. */
    private var earlyAnswer: String? = null

    /** Opens the installation used last. */
    fun start() = begin(AppState.Starting) {
        saved.load()
        pending = stored { storage.pendingSignIn.read() }?.let(PendingSignIn::decode)
        canResumeProvisional = pending?.newAddress != null
        isStarted = true
        val answer = earlyAnswer
        earlyAnswer = null
        if (answer == null || !finishSignIn(answer)) openActive(restoring = true)
    }

    /** Tries again what led to [AppState.Failed]. */
    fun retry() {
        when (val step = (shown.value as? AppState.Failed)?.during) {
            AppState.Step.Start -> start()
            is AppState.Step.Open -> open(step.installation, restoring = retryRestores)
            is AppState.Step.SignOut -> signOut(step.installation)
            null -> Unit
        }
    }

    /** Gives up a saved list that cannot be read, with the tokens and data of its installations. */
    fun startOver() {
        if ((shown.value as? AppState.Failed)?.failure?.problem != Problem.SAVED_LIST_UNREADABLE) return
        begin(AppState.Starting) {
            stored { storage.deleteEverything() }
            lock.switchOff()
            start()
        }
    }

    // Installations

    /** Lets the user enter an address. */
    fun addInstallation() {
        if (isStarted) show(AppState.Connect())
    }

    /**
     * Stops the check of an address, so that the user can correct it. Without one, leaves the
     * connect screen for the active installation, when there is one.
     */
    fun cancelAdding() {
        when (val current = shown.value) {
            is AppState.Checking -> show(AppState.Connect(current.input))

            is AppState.Connect -> openActive()

            else -> {
                val installation = current.installation
                if (installation != null && registry.value?.find(installation.id) == null) {
                    show(AppState.Connect(installation.displayName))
                }
            }
        }
    }

    /** Checks the address the user entered, or opens its installation when it is already saved. */
    fun connect(input: String) {
        if (!isStarted) return
        val address =
            try {
                InstallationAddress.parse(input)
            } catch (e: InstallationAddress.ParseException) {
                return show(AppState.Connect(input, ConnectProblem.NotAnAddress(e.problem)))
            }
        val known = saved(registry.value?.find(address)?.id)
        if (known == null) check(input, address) else open(known.id)
    }

    /** Re-selecting the current row keeps its screens unless it cancels a provisional sign-in. */
    fun chooseFromList(id: UUID) {
        val waiting = pending
        val cancelsSignIn = waiting?.newAddress != null && waiting.installationId != id
        if (shown.value.installation?.id != id || cancelsSignIn) open(id)
    }

    /** Makes an installation the active one and shows it. */
    fun open(id: UUID) {
        if (!isStarted || id in removing.value) return
        val installation = saved(id) ?: connections.known(id) ?: return
        open(installation)
    }

    private fun open(installation: Installation, restoring: Boolean = false) {
        if (!isStarted || installation.id in removing.value) return
        val target = saved(installation.id) ?: connections.known(installation.id) ?: installation
        begin(AppState.Loading(target), restoring) {
            // Restoring the last screen at startup leaves an unfinished browser sign-in alone.
            if (!restoring) activate(target.id)
            load(target)
        }
    }

    /** Signs out of an installation and deletes it from this phone. If that fails, it stays in the list. */
    fun remove(id: UUID) {
        val installation = saved(id) ?: return
        stillSaved.value = null
        beingRemoved.update { it + id }
        if (shown.value.installation?.id == id) show(AppState.SigningOut(installation))
        // Not part of the work: it goes on when the user opens another installation.
        scope.launch {
            try {
                connections.signOut(installation)
                if (pending?.installationId == id) usePending()
                val left = saved.update { it.remove(id) }
                connections.forget(id)
                exchanges.remove(id)
                if (left.installations.isEmpty()) lock.switchOff()
            } catch (_: ApiException.StorageUnavailable) {
                stillSaved.value = installation
            }
            beingRemoved.update { it - id }
            if (shown.value.installation?.id == id) openActive(restoring = true)
        }
    }

    fun dismissNotRemoved() {
        stillSaved.value = null
    }

    private fun openActive(restoring: Boolean = false) {
        val active = registry.value?.active
        when {
            active == null -> show(AppState.Connect(), restoring)

            // The end of its removal shows the next screen.
            active.id in removing.value -> show(AppState.SigningOut(active))

            else -> open(active, restoring)
        }
    }

    private fun check(input: String, address: InstallationAddress) = begin(AppState.Checking(input, address)) {
        // A different, valid address replaces the provisional one even if discovery fails.
        discardProvisionalIf { it.newAddress != address }
        val endpoints = connections.discover(address)
        // An installation with this address may be on its way out.
        saved.load().find(address)?.let { known -> removing.first { known.id !in it } }
        val old = saved.load().find(address)
        val installation = old ?: connections.known(address)
            ?: pending?.takeIf { it.newAddress == address }
                ?.let { Installation(it.installationId, address, clock.instant()) }
            ?: Installation(UUID.randomUUID(), address, clock.instant())
        activate(installation.id)
        connections.keep(installation, endpoints)
        load(installation)
    }

    /** Returns null for an installation that is on its way out. */
    private fun saved(id: UUID?): Installation? =
        registry.value?.find(id)?.takeIf { isStarted && it.id !in removing.value }

    private suspend fun activate(id: UUID) {
        // A provisional sign-in leaves the previous installation active in the registry.
        // Returning to it must still retire the provisional request across restarts.
        discardProvisionalIf { it.installationId != id }
        if (saved(id) != null && saved.load().activeId != id) saved.update { it.select(id, clock.instant()) }
    }

    private suspend fun discardProvisionalIf(mismatch: (PendingSignIn) -> Boolean) {
        val waiting = pending
        if (waiting?.newAddress != null && mismatch(waiting)) {
            // Keep the request until deletion succeeds so a failed switch can be retried.
            stored { storage.pendingSignIn.delete() }
            pending = null
        }
    }

    private fun tokensFor(installation: Installation): TokenStore {
        val store = TokenDocument(storage.tokens(installation.id))
        if (registry.value?.find(installation.id) != null) return store
        return ProvisionalTokenStore(store) { check(remember(installation).id == installation.id) }
    }

    /** An exchange can finish while a different installation is on screen. */
    private suspend fun remember(installation: Installation): Installation {
        saved.load().find(installation.id)?.let { return it }
        val updated = saved.update { list ->
            if (list.find(installation.address) != null) return@update list
            val now = clock.instant()
            if (shown.value.installation?.id == installation.id || list.activeId == null) {
                list.add(installation.address, installation.id, now)
            } else {
                Registry(list.installations + installation.copy(lastUsed = now), list.activeId)
            }
        }
        return updated.find(installation.address) ?: installation
    }

    private suspend fun load(installation: Installation) {
        replace(AppState.Loading(installation))
        val session = connections.to(installation).session
        exchanges[installation.id]?.let { exchange ->
            exchange.join()
            if (exchanges[installation.id] === exchange) exchanges.remove(installation.id)
        }
        if (!session.isSignedIn()) return showSignIn(installation, null)
        val published = remember(installation)
        try {
            replace(ready(published, session.bootstrap(), session))
        } catch (_: ApiException.SessionEnded) {
            showSignIn(published, SignInNotice.SESSION_ENDED)
        }
    }

    private fun ready(installation: Installation, bootstrap: Bootstrap, session: Session): AppState.Ready {
        val services = Services(session, decoding, clock) { refresh(installation.id) }
        return AppState.Ready(installation, bootstrap, session, Screens(services, Home.of(bootstrap), scope.child()))
    }

    // Session

    fun signIn() {
        val installation = (shown.value as? AppState.SignIn)?.installation ?: return
        begin(AppState.SigningIn(installation)) {
            val endpoints = connections.to(installation).endpoints
            val newAddress = installation.address.takeIf { saved(installation.id) == null }
            val next = PendingSignIn(installation.id, SignInAttempt.start(), newAddress)
            stored { storage.pendingSignIn.write(next.encode()) }
            pending = next
            page.value = next.attempt.authorizationUrl(installation.address, endpoints, installation.id, deviceName)
        }
    }

    fun browserOpened() {
        page.value = null
        isBrowserOpen = true
    }

    /** The user is back without an answer. One that comes later is still accepted. */
    fun browserClosed() = leaveBrowser(null)

    fun browserMissing() = leaveBrowser(SignInNotice.NO_BROWSER)

    /** The app is no longer on the screen, perhaps because the browser is. */
    fun leftScreen() = lock.left(isSigningIn = isBrowserOpen)

    /** The browser opened the app with [callback], which may come from anywhere. */
    fun browserAnswered(callback: String) {
        if (isStarted) finishSignIn(callback) else earlyAnswer = callback
    }

    fun signOut() {
        (shown.value as? AppState.Ready)?.let { signOut(it.installation) }
    }

    private fun signOut(installation: Installation) {
        // Not part of the work: it goes on when the user opens another installation.
        val ending = scope.async { runCatching { connections.signOut(installation) } }
        begin(AppState.SigningOut(installation)) {
            ending.await().getOrThrow()
            replace(AppState.SignIn(installation))
        }
    }

    /**
     * Asks again what the user may do. Called when the app comes back to the front, and when
     * a request of any screen ends with [ApiException.SessionEnded].
     */
    fun refresh() {
        (shown.value as? AppState.Ready)?.let { refresh(it.installation.id) }
    }

    /** Does nothing when [id] is no longer shown, or while the same question is on its way. */
    private fun refresh(id: UUID) {
        val ready = (shown.value as? AppState.Ready)?.takeIf { it.installation.id == id } ?: return
        if (refreshing?.isActive == true && refreshing === work) return
        begin(ready, restoring = true) {
            try {
                val bootstrap = ready.session.bootstrap()
                ready.screens.show(Home.of(bootstrap))
                replace(ready.copy(bootstrap = bootstrap))
            } catch (_: ApiException.SessionEnded) {
                showSignIn(ready.installation, SignInNotice.SESSION_ENDED)
            } catch (e: ApiException) {
                // After any other failure the user goes on with what is known.
                if (e is ApiException.Forbidden) throw e
            }
        }
        refreshing = work
    }

    private fun leaveBrowser(notice: SignInNotice?) {
        val installation = shown.value.installation
        if (isBrowserOpen && installation != null) show(AppState.SignIn(installation, notice))
    }

    /** Returns false when [callback] changes nothing. */
    private fun finishSignIn(callback: String): Boolean {
        val request = pending ?: return false
        val attempt = request.attempt
        val id = request.installationId
        if (id in removing.value) return false
        // The redirect can arrive before or after startup restores the previous screen.
        val installation = when {
            shown.value != AppState.Starting && !canResumeProvisional ->
                shown.value.installation?.takeIf { it.id == id }

            request.newAddress != null && registry.value?.find(request.newAddress) == null ->
                Installation(id, request.newAddress, clock.instant())

            else -> registry.value?.active?.takeIf { it.id == id }
        } ?: return false
        val refusal =
            try {
                attempt.codeFrom(callback)
                null
            } catch (e: SignInException.Refused) {
                e
            } catch (_: SignInException) {
                leaveBrowser(SignInNotice.NOT_ACCEPTED)
                return false
            }
        begin(AppState.SigningIn(installation)) {
            activate(installation.id)
            if (refusal != null) {
                usePending()
                val byUser = refusal.error == "access_denied"
                return@begin showSignIn(installation, if (byUser) null else SignInNotice.NOT_ACCEPTED)
            }
            val session = connections.to(installation).session
            usePending()
            val exchange = scope.async { runCatching { session.signIn(attempt, callback) } }
            exchanges[installation.id] = exchange
            try {
                exchange.await().getOrThrow()
            } catch (_: ApiException.SessionEnded) {
                return@begin showSignIn(installation, SignInNotice.NOT_ACCEPTED)
            } catch (_: ApiException.StorageUnavailable) {
                // Signed in. The session stores the tokens when it is used next.
            }
            load(installation)
        }
        return true
    }

    /** An attempt is good for one answer. */
    private suspend fun usePending() {
        pending = null
        stored { storage.pendingSignIn.delete() }
    }

    /** Whoever sees the sign-in screen has nothing of the server left on the phone. */
    private suspend fun showSignIn(installation: Installation, notice: SignInNotice?) {
        currentCoroutineContext().ensureActive()
        // A provisional installation has no data; tile deletion affects other installations.
        if (saved(installation.id) != null) connections.signOut(installation)
        replace(AppState.SignIn(installation, notice))
    }

    // The screen

    private fun begin(first: AppState, restoring: Boolean = false, block: suspend () -> Unit) {
        show(first, restoring)
        work = scope.launch {
            try {
                lock.awaitOpen()
                block()
            } catch (e: Exception) {
                ensureActive()
                fail(e, restoring)
            }
        }
    }

    private fun show(next: AppState, restoring: Boolean = false) {
        work?.cancel()
        if (!restoring) canResumeProvisional = false
        replace(next)
    }

    /** Shows [next] while the work goes on. */
    private fun replace(next: AppState) {
        page.value = null
        isBrowserOpen = false
        retryRestores = false
        val left = (shown.value as? AppState.Ready)?.screens
        if (left != (next as? AppState.Ready)?.screens) left?.close()
        shown.value = next
    }

    private fun fail(e: Exception, restoring: Boolean) {
        val failure = Failure.of(e) ?: throw e
        val current = shown.value
        if (current is AppState.Checking) {
            return replace(AppState.Connect(current.input, ConnectProblem.CheckFailed(current.address, failure)))
        }
        val installation = current.installation
        val step =
            when {
                installation == null -> AppState.Step.Start
                current is AppState.SigningOut -> AppState.Step.SignOut(installation)
                else -> AppState.Step.Open(installation)
            }
        replace(AppState.Failed(failure, step))
        retryRestores = restoring && step is AppState.Step.Open
    }
}
