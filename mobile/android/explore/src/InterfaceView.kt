package com.serviceradar.mobile.explore

import com.serviceradar.mobile.dashboards.SrqlRow
import com.serviceradar.mobile.dashboards.view.Formats
import com.serviceradar.mobile.dashboards.view.NO_VALUE
import com.serviceradar.mobile.dashboards.view.RowView

/** An interface of a device. */
object InterfaceView {
    fun row(source: SrqlRow): ExploreRow = ExploreRow(source.text("interface_uid"), source) {
        val mark = interfaceMark(source)
        val details = listOfNotNull(source.text("if_alias"), speedText(source))
        RowView(title(source), details.joinToString(", ").ifEmpty { null }, mark.word, mark.severity)
    }

    fun title(source: SrqlRow): String = source.firstOf("if_name", "if_descr", "interface_uid") ?: NO_VALUE

    fun fields(source: SrqlRow, formats: Formats): List<RowView.Field> {
        val fields = FieldList(source, formats)
        fields.addField("Description", "if_descr")
        fields.addField("Alias", "if_alias")
        fields.addField("Type", "if_type_name")
        fields.add("Speed", speedText(source))
        fields.addField("MTU", "mtu")
        fields.addField("MAC address", "if_phys_address")
        fields.add("IP addresses", source.joined("ip_addresses"))
        fields.addField("Index", "if_index")
        fields.addTime("Seen", "timestamp")
        return fields.all
    }

    /** What its counters are stored under. */
    fun index(source: SrqlRow): Long? = source.long("if_index")
}
