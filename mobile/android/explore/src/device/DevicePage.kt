package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.core.ApiException
import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.explore.Alert
import com.serviceradar.mobile.explore.DeviceView
import com.serviceradar.mobile.explore.PartState
import com.serviceradar.mobile.explore.instant
import com.serviceradar.mobile.explore.nested
import com.serviceradar.mobile.explore.state.DeviceCounts
import com.serviceradar.mobile.explore.state.LogLine
import com.serviceradar.mobile.explore.state.TimeAxis
import com.serviceradar.mobile.explore.state.siteText
import com.serviceradar.mobile.explore.text
import com.serviceradar.mobile.ui.drawing.Sample
import java.time.Duration
import java.time.Instant
import java.time.temporal.ChronoUnit

/** The parts of the page of a device. Those with [isAsked] have a place only when something is known for them. */
enum class DeviceSection(val title: String, val isAsked: Boolean = true) {
    LAST_REPLY("Last reply"),
    AVAILABILITY("Availability"),
    LOGS("Logs"),
    ALERTS("Alerts"),
    PORTS("Ports"),
    MEASURES("Measures"),
    BUSIEST_PORTS("Busiest ports", isAsked = false),
    CAMERAS("Cameras"),
    RELATED("Related", isAsked = false),
    FACTS("Facts", isAsked = false),
    ;

    companion object {
        /** What happened stands first on the page of a device that is offline. */
        internal fun inOrder(isOffline: Boolean): List<DeviceSection> = if (isOffline) {
            listOf(LAST_REPLY, AVAILABILITY, LOGS, ALERTS, MEASURES, PORTS, CAMERAS, RELATED, FACTS)
        } else {
            listOf(ALERTS, AVAILABILITY, PORTS, MEASURES, BUSIEST_PORTS, CAMERAS, RELATED, FACTS)
        }
    }
}

/** The rows of an answer. [hasMore] when the server has more than these. */
data class Rows(val rows: List<SrqlRow>, val hasMore: Boolean = false)

/** The replies of a device before it went offline. */
data class LastReply(val at: Instant, val samples: List<Sample>, val axis: TimeAxis) {
    /** "Last reply at 11:42". A minute is the unit of the measurements. */
    fun title(formats: Formats, now: Instant): String = "Last reply at ${formats.point(at, now)}"
}

/**
 * All that the app knows about a device. Null is a question that it does not ask, because the user may not see the
 * answer or because it says nothing about this device now.
 */
data class DevicePage(
    val identity: PartState<SrqlRow> = PartState.Loading,
    val changes: PartState<Rows>? = null,
    val alerts: PartState<Rows>? = null,
    val lastReplies: PartState<Rows>? = null,
    val lastLogs: PartState<Rows>? = null,
    val site: PartState<DeviceCounts>? = null,
    val interfaces: PartState<Rows>? = null,
    val rates: PartState<PortRates>? = null,
    val cameras: PartState<Rows>? = null,
    /** What was measured in the last 24 hours. */
    val lastDay: Map<Measure.Source, PartState<Rows>> = emptyMap(),
    val choice: MeasureChoice = MeasureChoice(),
    /** For the source and the range of the [choice]. */
    val measured: PartState<Rows>? = null,
) {
    val device: SrqlRow?
        get() = (identity as? PartState.Shown)?.value

    val isOffline: Boolean
        get() = device?.let { DeviceState.of(it) } == DeviceState.OFFLINE

    /** "core-sw-01" */
    val name: String?
        get() = device?.let(::shortName)

    private val sources: List<PartState<*>>
        get() = listOfNotNull(changes, alerts, lastReplies, lastLogs, interfaces, cameras) + lastDay.values

    /** Some parts may still get a place. */
    val isLoading: Boolean
        get() = sources.any { it == PartState.Loading }

    /** The parts that have a place on the page, in their order. The value says whether it failed, and can be loaded again. */
    fun sections(now: Instant): Map<DeviceSection, Boolean> = DeviceSection.inOrder(isOffline).mapNotNull { section ->
        when (section) {
            DeviceSection.LAST_REPLY -> place(lastReply(now) != null, lastReplies)
            DeviceSection.AVAILABILITY -> place(uptime(now) != null, changes)
            DeviceSection.LOGS -> place(rows(lastLogs).isNotEmpty(), lastLogs)
            DeviceSection.ALERTS -> place(openAlerts().isNotEmpty(), alerts)
            DeviceSection.PORTS -> place(ports() != null, interfaces)
            DeviceSection.MEASURES -> place(measures().isNotEmpty(), *lastDay.values.toTypedArray())
            DeviceSection.BUSIEST_PORTS -> place(ports()?.busiest?.isNotEmpty() == true)
            DeviceSection.CAMERAS -> place(cameras().isNotEmpty(), cameras)
            DeviceSection.RELATED, DeviceSection.FACTS -> false
        }?.let { section to it }
    }.toMap()

    /** Null without a place. What the user may not see and the server cannot give has none. */
    private fun place(hasData: Boolean, vararg sources: PartState<*>?): Boolean? = when {
        hasData -> false
        sources.any { (it as? PartState.Failed)?.error.isWorthATry() } -> true
        else -> null
    }

    /** Why a [section] has nothing to show. */
    fun failure(section: DeviceSection): ApiException? = when (section) {
        DeviceSection.LAST_REPLY -> listOf(lastReplies)
        DeviceSection.AVAILABILITY -> listOf(changes)
        DeviceSection.LOGS -> listOf(lastLogs)
        DeviceSection.ALERTS -> listOf(alerts)
        DeviceSection.PORTS -> listOf(interfaces)
        DeviceSection.MEASURES -> lastDay.values.toList()
        DeviceSection.CAMERAS -> listOf(cameras)
        DeviceSection.BUSIEST_PORTS, DeviceSection.RELATED, DeviceSection.FACTS -> emptyList()
    }.firstNotNullOfOrNull { state -> (state as? PartState.Failed)?.error?.takeIf { it.isWorthATry() } }

    /**
     * A device about which nothing is known gets one sentence, in place of parts that say so one by one. It is true
     * only when the server was asked for all measurements and had none.
     */
    private fun hasNothing(now: Instant): Boolean {
        if (Measure.Source.entries.any { lastDay[it] != PartState.Empty }) return false
        val row = device?.takeIf { it.instant("availability_changed_at") == null } ?: return false
        return DeviceState.of(row) == DeviceState.UNKNOWN && !isLoading && sections(now).keys.none { it.isAsked }
    }

    /** What is known about the device itself. Null until it is here. */
    fun view(formats: Formats, now: Instant): DeviceView? {
        val view = DeviceView.of(device ?: return null, formats, now)
        val isSilent = view.note == null && hasNothing(now)
        return if (isSilent) view.copy(note = "No measurements in the last 24 hours.") else view
    }

    /** The last lines of a device that is offline, the newest first. */
    fun logs(formats: Formats, now: Instant): List<LogLine> = rows(lastLogs).map { LogLine.of(it, formats, now) }

    fun cameras(): List<SrqlRow> = rows(cameras)

    fun lastReply(now: Instant): LastReply? {
        val axis = device?.let { axis(it, now) } ?: return null
        val samples = Measure.replies(rows(lastReplies))
        return samples.lastOrNull { it.value != null }?.let { LastReply(it.at, samples, axis) }
    }

    fun uptime(now: Instant): Uptime? {
        val changes = (changes as? PartState.Shown)?.value
            ?: Rows(emptyList()).takeIf { changes == PartState.Empty } ?: return null
        return device?.let { Uptime.of(it, changes.rows, changes.hasMore, now) }
    }

    /** "12 of 31 devices are offline at Porto" */
    fun siteText(): String? {
        val counts = (site as? PartState.Shown)?.value ?: return null
        return siteText(counts, device?.let(::siteOf))
    }

    fun openAlerts(): List<Alert> = rows(alerts).map(::Alert).filter { it.isOpen }

    /** The one of the answer bar: the most severe one that nobody acknowledged, the oldest of several. */
    fun alertToAnswer(): Alert? = openAlerts().minWithOrNull(
        compareBy({ it.isAcknowledged }, { severityRank(it) }, { it.triggeredAt ?: Instant.MAX }),
    )

    private fun severityRank(alert: Alert) = when (alert.severity) {
        Severity.CRITICAL -> 0
        Severity.WARNING -> 1
        else -> 2
    }

    /** Null before all is known that decides what is wrong with them. */
    fun ports(): DevicePorts? {
        val found = (interfaces as? PartState.Shown)?.value ?: return null
        if (device == null || (!isOffline && (rates == null || rates == PartState.Loading))) return null
        val rates = (rates as? PartState.Shown)?.value ?: PortRates.NONE
        return DevicePorts.of(found.rows, rates, isOffline, found.hasMore)
    }

    /** Whether nobody knows which ports had errors, because the question was not answered. */
    private val lacksErrors: Boolean
        get() = !isOffline && ports() != null && when (rates) {
            is PartState.Shown -> rates.value.errorsFailure.isWorthATry()
            is PartState.Failed -> rates.error.isWorthATry()
            else -> false
        }

    /** What is not known about the ports. The user can ask again. */
    val portsNote: String?
        get() = "The errors of the ports could not be loaded.".takeIf { lacksErrors }

    /** Whether the ports have a load, which is not known of a device that is offline. */
    private val hasLoads: Boolean
        get() = !isOffline && (rates as? PartState.Shown)?.value?.let { it.received + it.sent }?.isNotEmpty() == true

    /** What the list of the ports says about its numbers: "Load now", or "As of 11:42". */
    fun portsState(formats: Formats, now: Instant): String? =
        ports()?.age(formats, now) ?: "Load now".takeIf { hasLoads }

    /** Those that have a measurement in the last 24 hours. */
    fun measures(): List<Measure> = Measure.entries.filter { measure ->
        lastDay[measure.source]?.let { answer -> measure.samples(rows(answer)).any { it.value != null } } == true
    }

    /** The one that is drawn: the chosen one, else the one of the alert in the answer bar. Null without any. */
    fun measure(): Measure? = measures().let { all ->
        choice.measure?.takeIf { it in all }
            ?: alertToAnswer()?.row?.text("metric_name")?.let { name -> all.find { it.isOf(name) } }
            ?: all.firstOrNull()
    }

    /** Null while its measurements are not here. */
    fun measureLine(now: Instant): MeasureLine? {
        val measure = measure() ?: return null
        val rows = when (measured) {
            is PartState.Shown -> measured.value.rows
            PartState.Empty -> emptyList()
            else -> return null
        }
        return MeasureLine(choice.range, measure.samples(rows), now)
    }

    private fun rows(state: PartState<Rows>?): List<SrqlRow> = (state as? PartState.Shown)?.value?.rows.orEmpty()

    companion object {
        private val AROUND: Duration = Duration.ofMinutes(30)

        /** The server keeps the changes longer, but nobody looks for the reason in so old lines. */
        private val OLD: Duration = Duration.ofDays(7)

        /** The time around the failure of an offline device. Null when it is not offline, or for too long. */
        fun axis(device: SrqlRow, now: Instant): TimeAxis? {
            val changed = device.instant("availability_changed_at") ?: return null
            if (DeviceState.of(device) != DeviceState.OFFLINE || changed < now - OLD) return null
            val start = (changed - AROUND).truncatedTo(ChronoUnit.MINUTES)
            val end = minOf(changed + AROUND, now).truncatedTo(ChronoUnit.MINUTES)
            return TimeAxis(start, maxOf(end, start + Duration.ofMinutes(1)))
        }

        fun siteOf(device: SrqlRow): String? = device.nested("tags").text("site")

        private fun ApiException?.isWorthATry() =
            this != null && this !is ApiException.Forbidden && this !is ApiException.Rejected
    }
}
