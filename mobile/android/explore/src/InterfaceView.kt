package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.Severity
import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.NO_VALUE
import com.serviceradar.mobile.dashboards.view.RowView
import com.serviceradar.mobile.explore.device.bitsPerSecond
import com.serviceradar.mobile.explore.device.rateText

/** An interface of a device. */
object InterfaceView {
    fun row(source: SrqlRow): ExploreRow = ExploreRow(source.text("interface_uid"), source) {
        val mark = interfaceMark(source)
        val details = listOfNotNull(source.text("if_alias"), bitsPerSecond(source)?.let(::rateText))
        RowView(title(source), details.joinToString(", ").ifEmpty { null }, mark.word, mark.severity)
    }

    fun title(source: SrqlRow): String = source.firstOf("if_name", "if_descr", "interface_uid") ?: NO_VALUE

    /** "Up, 1 Gbit/s". A port without a link has no speed. */
    fun state(source: SrqlRow): String = interfaceMark(source).run {
        listOfNotNull(
            word,
            bitsPerSecond(source)?.let(::rateText).takeIf {
                severity == Severity.OK
            },
        ).joinToString(", ")
    }

    fun severity(source: SrqlRow): Severity? = interfaceMark(source).severity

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
