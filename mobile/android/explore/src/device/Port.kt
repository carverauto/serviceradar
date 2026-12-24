package com.serviceradar.mobile.explore.device

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.numberText
import com.serviceradar.mobile.explore.InterfaceView
import com.serviceradar.mobile.explore.isTrue
import com.serviceradar.mobile.explore.long
import com.serviceradar.mobile.explore.number
import com.serviceradar.mobile.explore.text
import kotlin.math.roundToInt

/** What a port does. Those that are not up have their groups in this order, each below its [title]. */
enum class PortState(val title: String) {
    UP("Up"),
    ERRORS("Up, errors in the last hour"),

    /** It is expected to have a link. */
    DOWN("Down"),

    /** Nobody named it or marked it, so nobody expects a link. */
    NO_LINK("No link"),

    /** By its administrator. */
    OFF("Switched off"),
    UNKNOWN("Unknown"),
    ;

    val isFault: Boolean
        get() = this == DOWN || this == ERRORS

    /** It has a link. Only then its load says something. */
    val isUp: Boolean
        get() = this == UP || this == ERRORS
}

/** A port of a device. [rate] is the larger one of its two directions in bits per second, when it was measured. */
data class Port(val row: SrqlRow, val state: PortState, val rate: Double? = null) {
    val name: String = InterfaceView.title(row)

    /** What its administrator calls it. */
    val alias: String? = row.text("if_alias")

    internal val index: Long = InterfaceView.index(row) ?: Long.MAX_VALUE

    internal val isPhysical: Boolean = row.text("interface_kind") == "physical"

    /** The one at the end of its name, as it is printed on the device. Null for a port that no cable goes into. */
    val number: String? = if (isPhysical) {
        name.takeLastWhile { it in '0'..'9' }.takeIf { it.length in 1..LONGEST_NUMBER } ?: row.text("if_index")
    } else {
        null
    }

    private val speed: Double? = bitsPerSecond(row)

    /** The [rate] as a part of the speed. */
    val load: Double? = speed?.let { rate?.div(it) }

    /** "60%", "under 1%" or, without a speed, "603.3 Mbit/s". */
    val value: String?
        get() = when {
            rate == null -> null
            load == null -> rateText(rate)
            load > 0 && load < 0.01 -> "under 1%"
            else -> "${(load * 100).roundToInt()}%"
        }

    /** Below its name: the [alias], and its state in a list where the ports have several. */
    fun detail(namesState: Boolean): String? =
        if (namesState) listOfNotNull(state.title, alias).joinToString(", ") else alias

    /** "603.3 Mbit/s of 1 Gbit/s" */
    val below: String?
        get() = if (rate == null || speed == null) null else "${rateText(rate)} of ${rateText(speed)}"

    companion object {
        /** [hasErrors] for the last hour. The first rule that is true counts. */
        internal fun state(row: SrqlRow, hasErrors: Boolean): PortState {
            val status = row.long("if_oper_status")
            return when {
                row.long("if_admin_status") == DOWN -> PortState.OFF

                status == DOWN ->
                    if (row.text("if_alias") != null || row.isTrue("favorited")) PortState.DOWN else PortState.NO_LINK

                status != UP -> PortState.UNKNOWN

                hasErrors -> PortState.ERRORS

                else -> PortState.UP
            }
        }

        private const val LONGEST_NUMBER = 4
        private const val UP = 1L
        private const val DOWN = 2L
    }
}

/** The speed of an interface. 0 counts as missing. */
internal fun bitsPerSecond(row: SrqlRow): Double? =
    listOf("speed_bps", "if_speed").firstNotNullOfOrNull { name -> row.number(name)?.takeIf { it > 0 } }

/** "4.5 Mbit/s", with one decimal at most. */
internal fun rateText(bits: Double): String {
    val (unit, name) = RATE_UNITS.firstOrNull { bits >= it.first } ?: RATE_UNITS.last()
    return "${numberText((bits / unit * 10).roundToInt() / 10.0)} $name"
}

private val RATE_UNITS = listOf(1e9 to "Gbit/s", 1e6 to "Mbit/s", 1e3 to "kbit/s", 1.0 to "bit/s")
