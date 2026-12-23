package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.appmodel.SavedQueryList
import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.dashboards.Answers
import com.serviceradar.mobile.dashboards.DashboardsApi
import com.serviceradar.mobile.dashboards.SrqlApi
import com.serviceradar.mobile.dashboards.attempt
import com.serviceradar.mobile.explore.AlertsApi
import com.serviceradar.mobile.explore.SrqlCatalog
import java.time.Clock
import kotlinx.coroutines.CoroutineDispatcher

/** What the screens of one installation ask for their data. */
class Services internal constructor(
    private val session: Session,
    decoding: CoroutineDispatcher,
    val savedQueries: SavedQueryList,
    internal val clock: Clock,
    internal val cameras: Cameras,
    onSessionEnded: () -> Unit,
) {
    private val answers = Answers(decoding, onSessionEnded)
    private var catalog: SrqlCatalog? = null

    internal val dashboards = DashboardsApi(session, decoding, onSessionEnded)
    internal val srql = SrqlApi(session, decoding, onSessionEnded)
    internal val alerts = AlertsApi(session, answers)

    /** Returns null when the server does not give it. The editor then has no suggestions. */
    internal suspend fun catalog(): SrqlCatalog? =
        catalog ?: attempt { SrqlCatalog.load(session, answers) }.getOrNull()?.also { catalog = it }
}
