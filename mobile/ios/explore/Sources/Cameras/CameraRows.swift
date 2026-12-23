import ServiceRadarCore
import ServiceRadarDashboards

/// What the server calls a camera that is available. The text comes from the maker's system, and the server compares
/// it exactly.
public let availableCameraStates = ["available", "online", "active", "healthy"]

extension RowPages {
    /// The rows are objects under the only column.
    public static let cameras = Self(
        key: { $0.counted.text("id") },
        view: { row, _ in
            let camera = row.counted
            return RowView(
                camera.first("display_name", "vendor"),
                [camera.text("display_name") == nil ? nil : camera.text("vendor")],
                mark: .camera(camera.text("availability_status")))
        })
}

extension Mark {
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

    /// Offline cameras stand first, then those that say nothing, and those that are online last.
    fileprivate var cameraRank: Int {
        switch self {
        case .camera("offline"): 0
        case .unknown: 1
        default: severity == .ok ? 3 : 2
        }
    }
}

public func cameraVendor(_ row: SRQLRow) -> String? { row.counted.text("vendor") }

/// Where the browser shows a camera of `RowPages.cameras`.
public func cameraPath(_ row: ExploreRow) -> String? { row.key.flatMap { webPagePath("/cameras", $0) } }

/// Whether a camera is online. The server does not know since when one is offline.
public struct CameraState: Equatable, Sendable {
    /// "Offline"
    public let word: String
    public let severity: Severity?
    /// "last active 3 h 10 min ago", for one that is not online.
    public let lastActive: String?

    public init(_ row: SRQLRow, _ context: RowContext) {
        let camera = row.counted
        let mark = Mark.camera(camera.text("availability_status"))
        (word, severity) = (mark.word, mark.severity)
        lastActive = camera.time("last_activity_at").flatMap { last in
            mark.severity == .ok || context.now.timeIntervalSince(last) < 120
                ? nil : "last active \(lengthText(from: last, to: context.now)) ago"
        }
    }

    public var isOnline: Bool { severity == .ok }

    /// "Offline, last active 3 h 10 min ago"
    public var text: String { [word, lastActive].compactMap(\.self).joined(separator: ", ") }
}

/// The cameras that are not online before the others, each page for itself: another page must not move the cameras
/// that the user looks at. `pages` has the number of rows of each.
public func faultsFirst(_ rows: [ExploreRow], pages: [Int]) -> [ExploreRow] {
    var ends = pages.reduce(into: [0]) { $0.append($0[$0.count - 1] + $1) }.dropFirst()
    ends.append(.max)
    let ranked = rows.enumerated().map { index, row in
        let rank = Mark.camera(row.source.counted.text("availability_status")).cameraRank
        return (page: ends.firstIndex { index < $0 } ?? 0, rank: rank, index: index, row: row)
    }
    return ranked.sorted { ($0.page, $0.rank, $0.index) < ($1.page, $1.rank, $1.index) }.map(\.row)
}

/// How many cameras are online.
public struct CameraTally: Equatable, Sendable {
    public let online: Int
    public let notOnline: Int
    /// All that are not online are offline.
    private let isAllOffline: Bool
    /// There are more cameras than these.
    private let isCut: Bool

    /// From the answer to `PartQuery.camerasByState`. Nil when it has no counts in it.
    public init?(_ rows: [SRQLRow]) {
        let states = rows.map(\.counted).compactMap { row in
            row.integer("cameras").map { (Mark.camera(row.text("availability_status")), Int($0)) }
        }
        guard !states.isEmpty else { return nil }
        self.init(states, isCut: false)
    }

    /// Of a list of cameras. Nil without a camera.
    public init?(of rows: [ExploreRow], hasMore: Bool) {
        if rows.isEmpty { return nil }
        self.init(rows.map { (.camera($0.source.counted.text("availability_status")), 1) }, isCut: hasMore)
    }

    private init(_ states: [(mark: Mark, count: Int)], isCut: Bool) {
        let others = states.filter { $0.mark.severity != .ok }
        notOnline = others.reduce(0) { $0 + $1.count }
        online = states.reduce(0) { $0 + $1.count } - notOnline
        isAllOffline = others.allSatisfy { $0.mark == .camera("offline") }
        self.isCut = isCut
    }

    /// "2 of 14 cameras are offline". Nil without a camera.
    public func sentence(_ formats: Formats) -> String? {
        let count = online + notOnline
        if count == 0 { return nil }
        let state = notOnline == 0 ? "online" : isAllOffline ? "offline" : "not online"
        if count == 1, !isCut { return "The camera is \(state)" }
        let all = "\(isCut ? "the first " : "")\(formats.count(count)) cameras"
        if notOnline == 0 { return isCut ? "\(capitalized(all)) are online" : "All \(all) are online" }
        return "\(formats.count(notOnline)) of \(all) \(isOrAre(notOnline)) \(state)"
    }
}
