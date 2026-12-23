import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// What a device says about itself.
public struct DeviceView: Equatable, Sendable {
    public let title: String
    /// What the user must know first, such as that the device was deleted.
    public let note: String?
    public let standing: DeviceStanding
    /// Without the domain, for the titles of pages below it.
    public let name: String
    /// How long it is in this state.
    public let length: String?
    /// "Switch at SITE01"
    public let place: String?
    public let fields: [RowView.Field]
    public let webPath: String?

    /// "Offline for 17 min"
    public var sentence: String { standing.rawValue + (length.map { " for \($0)" } ?? "") }

    public init(_ row: SRQLRow, uid: String, _ context: RowContext) {
        title = ExploreList.devices.view(of: row, context).title
        note =
            row.text("deleted_at") != nil
            ? "This device was deleted."
            : row.bool("is_active") == false ? "This device is out of service." : nil
        standing = DeviceStanding(row.text("availability_state"))
        name = deviceName(row) ?? title
        length = row.time("availability_changed_at").map { lengthText(from: $0, to: context.now) }
        place = devicePlace(row)
        webPath = webPagePath("/devices", uid)

        var list = FieldList(row, context)
        list.add("Name", field: "name")
        list.add("Hostname", field: "hostname")
        list.add("IP address", field: "ip")
        list.add("MAC address", field: "mac")
        list.add("Type", field: "device_type")
        list.add("Vendor", field: "vendor_name")
        list.add("Model", field: "model")
        let system = row.object("os")
        list.add(
            "Operating system", [system.text("name"), system.text("version")].compactMap(\.self).joined(separator: " "))
        list.add("Serial number", row.object("hw_info").text("serial_number"))
        list.add("First seen", time: "first_seen_time")
        list.add("Last seen", time: "last_seen_time")
        list.add("Found by", row.texts("discovery_sources"))
        list.add("Agent", field: "agent_id")
        list.add("Device ID", uid)
        fields = list.fields
    }
}

extension ExploreQuery.Scope {
    /// Nil for a list that has nothing of a single device. `row` is the device, once it is known.
    public static func device(_ uid: String, row: SRQLRow?, in list: ExploreList) -> Self? {
        // The warehouse compares events exactly and knows no other names of a device.
        device(uid, names: [row?.text("hostname"), row?.text("ip")].compactMap(\.self), in: list)
    }
}

extension SRQLRow {
    /// A list of texts, or a text, as one text.
    func texts(_ name: String) -> String? {
        guard case .array(let items)? = self[name] else { return text(name) }
        let texts = items.compactMap { item -> String? in ["item": item].text("item") }
        return texts.isEmpty ? nil : texts.joined(separator: ", ")
    }
}

// The rows of the sections of a device.
extension RowPages {
    public static let interfaces = Self(
        key: { $0.text("interface_uid") },
        view: { row, _ in
            RowView(
                row.first("if_name", "if_descr", "interface_uid"),
                [row.text("if_alias"), row.speedInBits.map(bitRateText)], mark: .interface(row))
        })
}

extension Mark {
    fileprivate static func interface(_ row: SRQLRow) -> Self {
        switch DevicePort(row, rate: nil, hasErrors: false).standing {
        case .up, .errors: Self(.ok, PortStanding.up.rawValue)
        case .down: Self(.critical, PortStanding.down.rawValue)
        case .noLink: Self(nil, PortStanding.noLink.rawValue)
        case .off: Self(nil, PortStanding.off.rawValue)
        case .unknown: .unknown
        }
    }
}

/// An interface, all from its row.
public struct InterfaceView: Equatable, Sendable {
    public let summary: RowView
    public let fields: [RowView.Field]

    public init(_ row: SRQLRow, _ context: RowContext) {
        summary = RowPages.interfaces.view(row, context)
        var list = FieldList(row, context)
        list.add("Description", field: "if_descr")
        list.add("Alias", field: "if_alias")
        list.add("Type", field: "if_type_name")
        list.add("Speed", row.speedInBits.map(bitRateText))
        list.add("MTU", field: "mtu")
        list.add("MAC address", field: "if_phys_address")
        list.add("IP addresses", row.texts("ip_addresses"))
        list.add("Index", field: "if_index")
        list.add("Seen", time: "timestamp")
        fields = list.fields
    }

    /// The number by which its counters know it.
    public static func index(_ row: SRQLRow) -> Int64? { row.integer("if_index") }
}
