package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.appmodel.screens.Cameras
import com.serviceradar.mobile.appmodel.screens.HomeDashboard
import com.serviceradar.mobile.appmodel.screens.Screens
import com.serviceradar.mobile.appmodel.screens.Services
import com.serviceradar.mobile.appmodel.screens.child
import com.serviceradar.mobile.cameras.CameraMedia
import com.serviceradar.mobile.cameras.CamerasApi
import com.serviceradar.mobile.cameras.LiveRequest
import com.serviceradar.mobile.cameras.NoCameraMedia
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.Bootstrap
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.core.SignInAttempt
import com.serviceradar.mobile.core.SignInException
import com.serviceradar.mobile.core.bootstrap
import com.serviceradar.mobile.core.string
import com.serviceradar.mobile.dashboards.Answers
import java.time.Clock
import java.util.UUID
import kotlin.random.Random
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
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Decides what the app shows. Views read the flows and call the methods.
 *
 * All calls and [scope] use one thread. Only large answers are read on [decoding]. At most one
 * piece of [work] may change the screen, and the next one cancels it, so a late answer never
 * reaches the screen. No piece starts and no request is sent while the app is locked: they wait, also
 * with a browser answer. Only what belongs to a live camera is sent all the same, so that it is
 * closed when the user leaves the app.
 */
class AppModel(
    transport: HttpTransport,
    private val storage: AppStorage,
    private val scope: CoroutineScope,
    private val deviceName: String,
    val lock: AppLock,
    private val clock: Clock = Clock.systemUTC(),
    private val decoding: CoroutineDispatcher = Dispatchers.Default,
    private val media: CameraMedia = NoCameraMedia,
    private val random: Random = Random.Default,
) {
    private val saved = SavedInstallations(storage.registry)

    /** An answer that is on its way still arrives while the app is locked, because it may hold new tokens. */
    private val lockedTransport =
        HttpTransport { request ->
            if (currentCoroutineContext()[LiveRequest] == null) lock.awaitOpen()
            transport.send(request)
        }
    private val answers = Answers(decoding, ::refresh)
    private val connections = Connections(lockedTransport, storage, scope, clock, answers, lock::awaitOpen)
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
    private var isStarted = false
    private var pending: PendingSignIn? = null
    private var isBrowserOpen = false

    /** Sign-ins whose code the server is checking. They go on when the user opens another installation. */
    private val exchanges = mutableMapOf<UUID, Deferred<Result<Unit>>>()

    /** Changes of alerts that the server has not answered yet, of installations that the user has left. */
    private val leftChanges = mutableMapOf<UUID, List<Job>>()

    /** A browser answer that arrived before the app had read what it belongs to. */
    private var earlyAnswer: String? = null

    /** Opens the installation used last. */
    fun start() = begin(AppState.Starting) {
        saved.load()
        pending = stored { storage.pendingSignIn.read() }?.let(PendingSignIn::decode)
        isStarted = true
        val answer = earlyAnswer
        earlyAnswer = null
        if (answer == null || !finishSignIn(answer)) openActive()
    }

    /** Tries again what led to [AppState.Failed]. */
    fun retry() {
        when (val step = (shown.value as? AppState.Failed)?.during) {
            AppState.Step.Start -> start()
            is AppState.Step.Open -> open(step.installation.id)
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
            else -> Unit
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

    /** Makes an installation the active one and shows it. */
    fun open(id: UUID) {
        val installation = saved(id) ?: return
        begin(AppState.Loading(installation)) {
            activate(id)
            load(installation)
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
                leave(installation)
                if (pending?.installationId == id) usePending()
                val left = saved.update { it.remove(id) }
                connections.forget(id)
                exchanges.remove(id)
                if (left.installations.isEmpty()) lock.switchOff()
            } catch (_: ApiException.StorageUnavailable) {
                stillSaved.value = installation
            }
            beingRemoved.update { it - id }
            if (shown.value.installation?.id == id) openActive()
        }
    }

    fun dismissNotRemoved() {
        stillSaved.value = null
    }

    private fun openActive() {
        val active = registry.value?.active
        when {
            active == null -> show(AppState.Connect())

            // The end of its removal shows the next screen.
            active.id in removing.value -> show(AppState.SigningOut(active))

            else -> open(active.id)
        }
    }

    private fun check(input: String, address: InstallationAddress) = begin(AppState.Checking(input, address)) {
        val endpoints = connections.discover(address)
        // An installation with this address may be on its way out.
        saved.load().find(address)?.let { known -> removing.first { known.id !in it } }
        val added = checkNotNull(saved.update { it.add(address, UUID.randomUUID(), clock.instant()) }.active)
        connections.keep(added, endpoints)
        load(added)
    }

    /** Returns null for an installation that is on its way out. */
    private fun saved(id: UUID?): Installation? =
        registry.value?.find(id)?.takeIf { isStarted && it.id !in removing.value }

    private suspend fun activate(id: UUID) {
        if (saved.load().activeId != id) saved.update { it.select(id, clock.instant()) }
    }

    private suspend fun load(installation: Installation) {
        replace(AppState.Loading(installation))
        val connection = connections.to(installation)
        val session = connection.session
        exchanges[installation.id]?.let { exchange ->
            exchange.join()
            if (exchanges[installation.id] === exchange) exchanges.remove(installation.id)
        }
        if (!session.isSignedIn()) return showSignIn(installation, null)
        try {
            replace(ready(installation, session.bootstrap(), connection))
        } catch (_: ApiException.SessionEnded) {
            showSignIn(installation, SignInNotice.SESSION_ENDED)
        }
    }

    private fun ready(installation: Installation, bootstrap: Bootstrap, connection: Connection): AppState.Ready {
        val user = bootstrap.user.string("id") ?: bootstrap.user.string("email").orEmpty()
        // Nothing is saved any more after the user has signed out.
        val own = scope.child()
        val queries = SavedQueryList(storage.savedQueries(installation.id), user, own, clock)
        val session = connection.session
        val api = CamerasApi(session, answers)
        val cameras = Cameras(api, installation.address, media, connection.live, own, clock, random)
        val services = Services(session, decoding, queries, clock, cameras, onSessionEnded = ::refresh)
        val screens = Screens(services, HomeDashboard.of(bootstrap), Areas(bootstrap), own, sending = scope)
        return AppState.Ready(installation, bootstrap, session, screens)
    }

    // Session

    fun signIn() {
        val installation = (shown.value as? AppState.SignIn)?.installation ?: return
        begin(AppState.SigningIn(installation)) {
            val endpoints = connections.to(installation).endpoints
            val next = PendingSignIn(installation.id, SignInAttempt.start())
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
    fun leftScreen() {
        // Before the lock closes, which holds every request back.
        (shown.value as? AppState.Ready)?.screens?.alerts?.sendWaiting()
        lock.left(isSigningIn = isBrowserOpen)
    }

    /** The browser opened the app with [callback], which may come from anywhere. */
    fun browserAnswered(callback: String) {
        if (isStarted) finishSignIn(callback) else earlyAnswer = callback
    }

    fun signOut() {
        (shown.value as? AppState.Ready)?.let { signOut(it.installation) }
    }

    private fun signOut(installation: Installation) {
        leaveScreens()
        // Not part of the work: it goes on when the user opens another installation.
        val ending = scope.async { runCatching { leave(installation) } }
        begin(AppState.SigningOut(installation)) {
            ending.await().getOrThrow()
            replace(AppState.SignIn(installation))
        }
    }

    /** The user is done with the installation. A session that ends by itself leaves the saved queries. */
    private suspend fun leave(installation: Installation) {
        // First, because the server may take long to answer, and the system can end the app before.
        val queries = runCatching { stored { storage.savedQueries(installation.id).delete() } }
        // They need the session.
        leftChanges.remove(installation.id)?.let { withTimeoutOrNull(MOST_WAIT_MILLIS) { it.joinAll() } }
        connections.signOut(installation)
        queries.getOrThrow()
    }

    /**
     * Asks again what the user may do. Called when the app comes back to the front, and when
     * a request of any screen ends with [ApiException.SessionEnded].
     */
    fun refresh() {
        val ready = shown.value as? AppState.Ready ?: return
        begin(ready) {
            try {
                val bootstrap = ready.session.bootstrap()
                ready.screens.show(HomeDashboard.of(bootstrap), Areas(bootstrap))
                replace(ready.copy(bootstrap = bootstrap))
            } catch (_: ApiException.SessionEnded) {
                showSignIn(ready.installation, SignInNotice.SESSION_ENDED)
            } catch (e: ApiException) {
                // After any other failure the user goes on with what is known.
                if (e is ApiException.Forbidden) throw e
            }
        }
    }

    private fun leaveBrowser(notice: SignInNotice?) {
        val installation = shown.value.installation
        if (isBrowserOpen && installation != null) show(AppState.SignIn(installation, notice))
    }

    /** Returns false when [callback] changes nothing. */
    private fun finishSignIn(callback: String): Boolean {
        val (installationId, attempt) = pending?.let { it.installationId to it.attempt } ?: return false
        // The user may have gone on to another installation.
        val expected = if (shown.value == AppState.Starting) registry.value?.active else shown.value.installation
        val installation = saved(expected?.id)?.takeIf { it.id == installationId } ?: return false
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
        connections.signOut(installation)
        replace(AppState.SignIn(installation, notice))
    }

    // The screen

    private fun begin(first: AppState, block: suspend () -> Unit) {
        show(first)
        work = scope.launch {
            try {
                lock.awaitOpen()
                block()
            } catch (e: Exception) {
                ensureActive()
                fail(e)
            }
        }
    }

    private fun show(next: AppState) {
        work?.cancel()
        replace(next)
    }

    /** Shows [next] while the work goes on. */
    private fun replace(next: AppState) {
        page.value = null
        isBrowserOpen = false
        val left = (shown.value as? AppState.Ready)?.screens
        if (left != (next as? AppState.Ready)?.screens) {
            leaveScreens()
            left?.close()
        }
        shown.value = next
    }

    /** What the user has done goes to the server also when they do not wait for it. */
    private fun leaveScreens() {
        val ready = shown.value as? AppState.Ready ?: return
        val changes = ready.screens.alerts.leave()
        if (changes.isNotEmpty()) leftChanges[ready.installation.id] = changes
    }

    private fun fail(e: Exception) {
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
    }

    private companion object {
        /** A server that does not answer must not keep the user signed in. */
        const val MOST_WAIT_MILLIS = 10_000L
    }
}
