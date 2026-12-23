import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// What a device says about itself.
public struct DeviceView: Equatable, Sendable {
    public let title: String
    /// What the user must know first, such as that the device was deleted.
    public let note: String?
    public let severity: Severity?
    /// "Offline for 17 min"
    public let sentence: String
    /// "Switch at SITE01"
    public let place: String?
    public let fields: [RowView.Field]
    public let webPath: String?

    public init(_ row: SRQLRow, uid: String, _ context: RowContext) {
        title = ExploreList.devices.view(of: row, context).title
        note =
            row.text("deleted_at") != nil
            ? "This device was deleted."
            : row.bool("is_active") == false ? "This device is out of service." : nil
        let mark = Mark.availability(row.text("availability_state"))
        severity = mark.severity
        let since = row.time("availability_changed_at")
        sentence = mark.word + (since.map { " for \(lengthText(from: $0, to: context.now))" } ?? "")
        let about = [row.text("device_type"), row.object("tags").text("site").map { "at \($0)" }]
            .compactMap(\.self).joined(separator: " ")
        place = about.isEmpty ? nil : capitalized(about)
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
    public static let availability = Self(
        key: { $0.text("id") },
        view: { row, context in
            func word(_ name: String) -> String { Mark.availability(row.text(name)).word }
            return RowView("\(word("from_state")) to \(word("to_state"))", [context.time("changed_at", of: row)])
        })

    public static let interfaces = Self(
        key: { $0.text("interface_uid") },
        view: { row, _ in
            RowView(
                row.first("if_name", "if_descr", "interface_uid"), [row.text("if_alias"), row.speed],
                mark: .interface(row))
        })

    /// The rows are objects under the only column.
    public static let cameras = Self(
        key: { $0.camera.text("id") },
        view: { row, _ in
            let camera = row.camera
            return RowView(
                camera.first("display_name", "vendor"),
                [camera.text("display_name") == nil ? nil : camera.text("vendor")],
                mark: .camera(camera.text("availability_status")))
        })
}

/// What the server calls a camera that is available. The text comes from the maker's system, and the server compares
/// it exactly.
public let availableCameraStates = ["available", "online", "active", "healthy"]

/// "2 of 14 cameras are offline", for a user who sees nothing else. Nil without a camera. `rows` are those of
/// `RowPages.cameras`.
func camerasTitle(_ rows: [ExploreRow], hasMore: Bool) -> String? {
    if rows.isEmpty { return nil }
    let marks = rows.map { Mark.camera($0.source.camera.text("availability_status")) }
    let missing = marks.filter { $0.severity != .ok }
    let state = missing.isEmpty ? "online" : missing.allSatisfy { $0 == .camera("offline") } ? "offline" : "not online"
    if rows.count == 1, !hasMore { return "The camera is \(state)" }
    let all = "\(hasMore ? "the first " : "")\(rows.count) cameras"
    if missing.isEmpty { return hasMore ? "\(capitalized(all)) are online" : "All \(all) are online" }
    return "\(missing.count) of \(all) \(isOrAre(missing.count)) \(state)"
}

public func cameraVendor(_ row: SRQLRow) -> String? { row.camera.text("vendor") }

/// Where the browser shows a camera of `RowPages.cameras`.
public func cameraPath(_ row: ExploreRow) -> String? { row.key.flatMap { webPagePath("/cameras", $0) } }

extension SRQLRow {
    fileprivate var camera: SRQLRow { self["payload"] == nil ? self : object("payload") }

    /// Nil when it is not known. 0 stands for that too.
    fileprivate var speed: String? {
        guard let bits = [number("speed_bps"), number("if_speed")].compactMap(\.self).first(where: { $0 > 0 }) else {
            return nil
        }
        return bits >= 1e9 ? "\(numberText(bits / 1e9)) Gbit/s" : "\(numberText(bits / 1e6)) Mbit/s"
    }
}

extension Mark {
    fileprivate static func interface(_ row: SRQLRow) -> Self {
        switch row.integer("if_oper_status") {
        case 1: Self(.ok, "Up")
        case 2: row.integer("if_admin_status") == 2 ? Self(nil, "Disabled") : Self(.critical, "Down")
        default: .unknown
        }
    }

    fileprivate static func camera(_ state: String?) -> Self {
        switch state {
        case let state? where availableCameraStates.contains(state): Self(.ok, "Online")
        case "unavailable", "offline": Self(.critical, "Offline")
        case "degraded": Self(.warning, "Degraded")
        case "missing": Self(.warning, "Missing")
        case let word?: Self(.unknown, word)
        case nil: .unknown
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
        list.add("Speed", row.speed)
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
