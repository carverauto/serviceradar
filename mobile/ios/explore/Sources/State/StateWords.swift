import Foundation
import ServiceRadarDashboards
import ServiceRadarDrawing

// The Android app says the same.

/// "1 device" or "1,940 devices".
func counted(_ count: Int, _ noun: String, _ formats: Formats) -> String {
    count == 1 ? "1 \(noun)" : "\(formats.count(count)) \(noun)s"
}

func isOrAre(_ count: Int) -> String { count == 1 ? "is" : "are" }
func wasOrWere(_ count: Int) -> String { count == 1 ? "was" : "were" }

/// "17 min". A clock of the phone that is late makes no negative time.
public func lengthText(from start: Date, to end: Date) -> String { durationText(max(0, end.timeIntervalSince(start))) }

/// The parts as one text, or nil when there is none.
func sentences(_ parts: String?...) -> String? {
    let parts = parts.compactMap(\.self)
    return parts.isEmpty ? nil : parts.joined(separator: " ")
}

func capitalized(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }

/// The word for a type without a word of its own.
let otherDevices = "devices"

/// What the app calls several devices of a type. A type without a word of its own is "devices".
func typeWord(_ type: String?) -> String {
    let words = [
        "access point": "access points", "camera": "cameras", "desktop": "desktops", "firewall": "firewalls",
        "hub": "hubs", "laptop": "laptops", "load balancer": "load balancers", "phone": "phones",
        "printer": "printers", "router": "routers", "server": "servers", "switch": "switches", "tablet": "tablets",
        "ups": "UPS",
    ]
    return type.flatMap { words[$0.lowercased().replacingOccurrences(of: "_", with: " ")] } ?? otherDevices
}
