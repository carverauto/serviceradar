import Foundation
import ServiceRadarExplore

/// What the chips and the search field of the camera list say. `text` is the same as a query.
public struct CameraQuery: Equatable, Sendable {
    /// Rows hold the stream profiles of their camera, so a page is not longer.
    public static let pageSize = 50
    public static let searchPrompt = "Camera name"
    public static let emptyText = "No cameras match."

    private static let states = ["Available", "Unavailable", "Degraded", "Missing"]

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
            ChipGroup("Availability", titles: Self.states),
            ChipGroup("Vendor", titles: vendors.union(vendor.map { [$0] } ?? []).sorted()),
        ]
    }

    /// The title of the choice in a group.
    public func choice(in group: String) -> String? { group == "Vendor" ? vendor : availability }

    /// Nil takes the filter of the group away.
    public mutating func choose(_ choice: String?, in group: String) {
        switch group {
        case "Availability" where choice.map(Self.states.contains) ?? true: availability = choice
        case "Vendor": vendor = choice
        default: break
        }
    }

    public mutating func setSearch(_ text: String) {
        search = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    public var text: String {
        var tokens = ["in:camera_sources"]
        if let availability { tokens.append("availability:\(availability.lowercased())") }
        if let vendor { tokens.append("vendor:\(SRQLText.quoted(vendor))") }
        if !search.isEmpty { tokens.append("display_name:\(SRQLText.quoted("%\(search)%"))") }
        return (tokens + ["sort:display_name:asc"]).joined(separator: " ")
    }
}
