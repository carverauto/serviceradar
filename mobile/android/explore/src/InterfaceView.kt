package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.NO_VALUE
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.explore.device.DevicePorts
import com.serviceradar.mobile.explore.device.Port
import com.serviceradar.mobile.explore.device.PortState
import com.serviceradar.mobile.explore.device.bitsPerSecond
import com.serviceradar.mobile.explore.device.rateText
import java.time.Instant

/** An interface of a device. */
object InterfaceView {
    fun title(source: SrqlRow): String = source.firstOf("if_name", "if_descr", "interface_uid") ?: NO_VALUE

    /** As in the list, but its errors are not known here. */
    fun state(source: SrqlRow): PortState = Port.state(source, hasErrors = false)

    /** "Up, 1 Gbit/s". A port without a link has no speed. */
    fun stateText(source: SrqlRow): String {
        val state = state(source)
        val speed = bitsPerSecond(source)?.takeIf { state == PortState.UP }
        return listOfNotNull(state.title, speed?.let(::rateText)).joinToString(", ")
    }

    /** "As of 11:42" for a port [ofOfflineDevice]. */
    fun age(source: SrqlRow, ofOfflineDevice: Boolean, formats: Formats, now: Instant): String? =
        source.instant("timestamp")?.takeIf { ofOfflineDevice }?.let { DevicePorts.ageText(it, formats, now) }

    fun fields(source: SrqlRow, formats: Formats): List<RowView.Field> {
        val fields = FieldList(source, formats)
        fields.addField("Description", "if_descr")
        fields.addField("Alias", "if_alias")
        fields.add("Type", source.text("if_type_name")?.let { KINDS[it] ?: it })
        fields.add("Speed", bitsPerSecond(source)?.let(::rateText))
        fields.addField("MTU", "mtu")
        fields.addField("MAC address", "if_phys_address")
        fields.add("IP addresses", source.joined("ip_addresses"))
        fields.addField("Index", "if_index")
        fields.addTime("Seen", "timestamp")
        return fields.all
    }

    /** The usual names in the list of the IANA, in plain words. */
    private val KINDS = mapOf(
        "ethernetCsmacd" to "Ethernet",
        "gigabitEthernet" to "Ethernet",
        "ieee80211" to "Wi-Fi",
        "ieee8023adLag" to "Link aggregation",
        "softwareLoopback" to "Loopback",
        "l2vlan" to "VLAN",
        "l3ipvlan" to "VLAN",
        "propVirtual" to "Virtual",
        "bridge" to "Bridge",
        "tunnel" to "Tunnel",
    )

    /** What its counters are stored under. */
    fun index(source: SrqlRow): Long? = source.long("if_index")
}
