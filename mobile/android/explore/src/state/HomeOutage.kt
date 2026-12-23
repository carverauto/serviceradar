package com.serviceradar.mobile.explore.state

import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.ui.drawing.FailedGroup
import com.serviceradar.mobile.ui.drawing.FailedSite
import com.serviceradar.mobile.ui.drawing.FailureStep
import java.time.Instant

/**
 * A line in the order of failure: a device, several devices of a type, or a site.
 *
 * [whole] is how many there are, when it is known. [steps] is empty when the server only counted the devices.
 */
data class FailureLine(
    val name: String,
    val count: Int,
    val whole: Int? = null,
    val steps: List<FailureStep> = emptyList(),
    val isFirst: Boolean = false,
) {
    /** When its devices stopped, each time once. */
    fun starts(formats: Formats, now: Instant): List<String> = steps.map { formats.point(it.at, now) }.distinct()
}

/** The outage as Home draws it. */
sealed interface HomeOutage {
    val lines: List<FailureLine>

    data class OfDevices(override val lines: List<FailureLine>) : HomeOutage {
        val groups: List<FailedGroup>
            get() = lines.map { FailedGroup(it.name, it.steps) }
    }

    /** More devices than there is room for, so that the server counted them. */
    data class OfTypes(override val lines: List<FailureLine>) : HomeOutage

    /** The sites that stopped first. The other sites of the sentence are only counted. */
    data class OfSites(private val named: List<FailureLine>, val more: FailureLine? = null) : HomeOutage {
        override val lines: List<FailureLine>
            get() = named + listOfNotNull(more)

        /** The named ones. Null when a time or a size is missing, and then there is nothing to draw. */
        val sites: List<FailedSite>?
            get() = named.map { line ->
                FailedSite(
                    line.name,
                    line.whole ?: return null,
                    line.count,
                    line.steps.firstOrNull()?.at ?: return null,
                )
            }
    }

    /** A line that stands below the outage. It leads to the devices of its [site], when it has one. */
    data class Other(val text: String, val site: String? = null)

    companion object {
        /** Null when nothing is offline, or when the sentence is about something else. */
        fun of(state: InstallationState, now: Instant): HomeOutage? {
            val scene = scene(state, at(state, now)) ?: return null
            return when {
                scene.speaksForItself || scene.offline == 0 -> null

                scene.sites.size > 1 -> sites(scene)

                scene.outage.byType.isNotEmpty() -> OfTypes(types(scene.outage.byType))

                // Those of the alerts alone would look like all of them.
                scene.outage.devices.isEmpty() -> null

                else -> OfDevices(devices(scene))
            }
        }

        /** An old state is told as it was then. */
        fun at(state: InstallationState, now: Instant): Instant = state.home?.at?.takeIf { state.isHomeOld(now) } ?: now

        /** What is offline too, but not part of the sentence. */
        fun others(state: InstallationState, now: Instant): List<Other> {
            val at = at(state, now)
            val verb: (Int) -> String = if (state.isHomeOld(now)) ::wasOrWere else ::isOrAre
            val scene = scene(state, at) ?: return emptyList()
            val longer = scene.longer.singleOrNull()?.let { device ->
                "${device.name} ${verb(1)} offline for ${lengthText(device.changedAt ?: at, at)}"
            } ?: scene.longer.size.takeIf { it > 0 }?.let { "$it more devices ${verb(it)} offline for days" }
            val sites = if (scene.alerts.isEmpty() || scene.isBroad) {
                emptyList()
            } else {
                scene.outage.bySite.filterKeys { it !in scene.sites }
                    .map { (site, count) ->
                        Other("${counted(count, "device")} ${verb(count)} offline at $site", site)
                    }
            }
            return listOfNotNull(longer?.let { Other(it) }) + sites
        }

        private fun scene(state: InstallationState, now: Instant) = state.home?.let { Scene(state, it.outage, now) }

        private fun sites(scene: Scene): OfSites {
            val drawn = scene.drawnSites
            val named = drawn.map { site ->
                val count = scene.outage.bySite.getValue(site)
                val steps = listOfNotNull(scene.since(site)?.let { FailureStep(it, count) })
                FailureLine(site, count, scene.outage.sizes[site], steps)
            }.sortedBy { it.steps.firstOrNull()?.at ?: Instant.MAX }
            val others = scene.sites - drawn.toSet()
            val more = others.takeIf { it.isNotEmpty() }?.let {
                FailureLine(counted(it.size, "more site"), it.sumOf(scene.outage.bySite::getValue))
            }
            return OfSites(named, more)
        }

        /** Types that have no word of their own are one line. */
        private fun types(counts: Map<String?, Int>) = counts.entries
            .groupBy({ typeWord(it.key) }, { it.value })
            .map { (word, parts) -> FailureLine(word.replaceFirstChar { it.uppercaseChar() }, parts.sum()) }

        /** All devices by their type, the largest first. Those without a word of their own are the last line. */
        fun allByType(state: InstallationState): List<FailureLine> {
            val (named, others) = types(state.home?.byType.orEmpty()).partition { it.name != OTHER_TYPES }
            return named.sortedByDescending { it.count } + others.map { it.copy(name = "Other devices") }
        }

        private const val OTHER_TYPES = "Devices"

        private fun devices(scene: Scene): List<FailureLine> {
            val first = scene.first.map { device ->
                FailureLine(device.name, 1, steps = listOfNotNull(device.step()), isFirst = true)
            }
            val later = (scene.recent - scene.first.toSet())
                .sortedWith(compareBy({ it.changedAt?.minute() ?: Long.MAX_VALUE }, { it.name }))
                .groupBy { typeWord(it.type) }
                .map { (word, devices) ->
                    val name = devices.singleOrNull()?.name ?: "${devices.size} $word"
                    FailureLine(name, devices.size, steps = devices.mapNotNull { it.step() })
                }
            return first + later
        }

        private fun StateDevice.step() = changedAt?.let { FailureStep(it, 1) }
    }
}
