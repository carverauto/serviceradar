import Foundation
import ServiceRadarDashboards
import ServiceRadarExplore

/// What the chips and the search field of the camera list say. `text` is the same as a query.
public struct CameraQuery: Equatable, Sendable {
    /// Rows hold the stream profiles of their camera, so a page is not longer.
    public static let pageSize = 50
    public static let searchPrompt = "Camera name"
    public static let emptyText = "No cameras match."

    /// The titles with their filters.
    private static let states: KeyValuePairs = [
        "Online": "availability:(\(availableCameraStates.joined(separator: ",")))",
        // As the web counts: every other camera, also one that is missing or has no state.
        "Not online": availableCameraStates.map { "!availability:\($0)" }.joined(separator: " "),
        "Degraded": "availability:degraded",
        "Missing": "availability:missing",
    ]

    /// The title of the choice. Nil for any.
    public private(set) var availability: String?
    public private(set) var vendor: String?
    /// Empty for no search.
    public private(set) var search = ""

    public init() {}

    /// The filters from left to right. The server has no list of the vendors, so these are the ones the user
    /// has seen.
    public func groups(vendors: Set<String>) -> [ChipGroup] {
        [
            ChipGroup("Availability", titles: Self.states.map(\.key)),
            ChipGroup("Vendor", titles: vendors.union(vendor.map { [$0] } ?? []).sorted()),
        ]
    }

    /// The title of the choice in a group.
    public func choice(in group: String) -> String? { group == "Vendor" ? vendor : availability }

    /// Nil takes the filter of the group away.
    public mutating func choose(_ choice: String?, in group: String) {
        switch group {
        case "Availability" where choice.map(Self.states.map(\.key).contains) ?? true: availability = choice
        case "Vendor": vendor = choice
        default: break
        }
    }

    public mutating func setSearch(_ text: String) {
        search = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// The cameras that stand first in the list of all cameras. There are 24 at most.
    public static let notOnlineFirst = text(states: "Not online") + " limit:\(mostNotOnline)"
    public static let mostNotOnline = 24
    public static let online = text(states: "Online")

    private static func text(states: String) -> String {
        var query = Self()
        query.choose(states, in: "Availability")
        return query.text
    }

    /// Without a filter and without a search.
    public var isPlain: Bool { self == Self() }

    public var text: String {
        var tokens = ["in:camera_sources"]
        if let state = Self.states.first(where: { $0.key == availability }) { tokens.append(state.value) }
        if let vendor { tokens.append("vendor:\(SRQLText.quoted(vendor))") }
        if !search.isEmpty { tokens.append("display_name:\(SRQLText.quoted("%\(search)%"))") }
        return (tokens + ["sort:display_name:asc"]).joined(separator: " ")
    }
}
