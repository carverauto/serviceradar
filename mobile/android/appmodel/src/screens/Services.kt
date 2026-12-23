package com.serviceradar.mobile.appmodel.screens

import com.serviceradar.mobile.core.Session
import com.serviceradar.mobile.dashboards.DashboardsApi
import java.time.Clock
import kotlinx.coroutines.CoroutineDispatcher

/** What the screens of one installation ask for their data. */
class Services internal constructor(
    session: Session,
    decoding: CoroutineDispatcher,
    internal val clock: Clock,
    onSessionEnded: () -> Unit,
) {
    internal val dashboards = DashboardsApi(session, decoding, onSessionEnded)
}
