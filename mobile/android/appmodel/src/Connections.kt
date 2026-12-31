package com.serviceradar.mobile.appmodel

import com.serviceradar.mobile.core.ApiClient
import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.core.Discovery
import com.serviceradar.mobile.core.HttpTransport
import com.serviceradar.mobile.core.IncompatibleInstallationException
import com.serviceradar.mobile.core.InstallationAddress
import com.serviceradar.mobile.core.OAuthClient
import com.serviceradar.mobile.core.OAuthEndpoints
import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.core.SignInStatus
import com.serviceradar.mobile.core.TokenStore
import com.serviceradar.mobile.core.Tokens
import java.time.Clock
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** The installation is ServiceRadar, but the app cannot sign in there. */
class SignInUnavailableException(val status: SignInStatus) : Exception("sign-in is unavailable: $status")

class Connection(val session: Session, val endpoints: OAuthEndpoints, val installation: Installation)

/** The one [Session] of each installation, made when the installation is first reached. */
class Connections(
    private val transport: HttpTransport,
    private val storage: AppStorage,
    private val scope: CoroutineScope,
    private val clock: Clock,
    private val tokensFor: (Installation) -> TokenStore,
) {
    private val open = mutableMapOf<UUID, Connection>()

    /**
     * Asks the installation at [address] how to sign in.
     *
     * @throws IncompatibleInstallationException when the app cannot work with it.
     * @throws SignInUnavailableException when it offers the app no sign-in.
     */
    suspend fun discover(address: InstallationAddress): OAuthEndpoints {
        val discovery: Discovery = ApiClient(address, transport).discover()
        if (discovery.signIn != SignInStatus.AVAILABLE) throw SignInUnavailableException(discovery.signIn)
        return discovery.oauth
    }

    /** Fails as [discover] does. */
    suspend fun to(installation: Installation): Connection =
        open[installation.id] ?: keep(installation, discover(installation.address))

    fun known(id: UUID): Installation? = open[id]?.installation

    fun known(address: InstallationAddress): Installation? =
        open.values.firstOrNull { it.installation.address == address }?.installation

    fun keep(installation: Installation, endpoints: OAuthEndpoints): Connection = open.getOrPut(installation.id) {
        val api = ApiClient(installation.address, transport)
        val tokens = tokensFor(installation)
        Connection(Session(api, OAuthClient(api, endpoints, clock), tokens, scope, clock), endpoints, installation)
    }

    /**
     * Deletes everything of [installation] except its entry in the list, and ends its session
     * on the server when that can be reached. Tokens that cannot be read are deleted all the
     * same; their session then lasts on the server until it runs out.
     *
     * @throws ApiException.StorageUnavailable when something could not be deleted.
     */
    suspend fun signOut(installation: Installation) {
        val cache = try {
            stored { storage.deleteCache(installation.id) }
            null
        } catch (e: ApiException.StorageUnavailable) {
            e
        }
        currentCoroutineContext().ensureActive()
        val document = TokenDocument(storage.tokens(installation.id))
        val session = open[installation.id]?.session ?: if (hasTokens(document)) reachable(installation) else null
        if (session != null) session.signOut() else stored { document.clear() }
        cache?.let { throw it }
    }

    fun forget(id: UUID) {
        open.remove(id)
    }

    /** Without tokens there is nothing to tell the server. */
    private suspend fun hasTokens(document: TokenDocument): Boolean = try {
        stored { document.load() } != null
    } catch (_: ApiException.StorageUnavailable) {
        false
    }

    private suspend fun reachable(installation: Installation): Session? = try {
        to(installation).session
    } catch (_: ApiException) {
        null
    } catch (_: IncompatibleInstallationException) {
        null
    } catch (_: SignInUnavailableException) {
        null
    }
}

/** Session retries a failed save with the same tokens. Refreshes must never re-add an installation. */
internal class ProvisionalTokenStore(private val store: TokenStore, publish: suspend () -> Unit) : TokenStore by store {
    private var beforeFirstSave: (suspend () -> Unit)? = publish

    override suspend fun save(tokens: Tokens) {
        beforeFirstSave?.invoke()
        beforeFirstSave = null
        store.save(tokens)
    }
}
