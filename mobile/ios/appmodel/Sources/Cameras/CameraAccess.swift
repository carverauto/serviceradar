import ServiceRadarCore

/// What the user may do with cameras. The server still decides on each request.
public struct CameraAccess: Equatable, Sendable {
    public enum Live: Equatable, Sendable {
        case available
        /// The user has no permission for it, and gets no stills either.
        case hidden
        /// The installation has none.
        case off
    }

    /// Whether a camera of a device opens.
    public let canOpen: Bool
    public let live: Live
    public let canSeeRecordings: Bool

    init(_ bootstrap: Bootstrap) {
        canOpen = bootstrap.access(to: .cameras) == .available
        let feature = bootstrap.features.first { $0.id == "camera_live_view" }
        live =
            if feature?.available == true {
                .available
            } else if feature == nil || feature?.reason == "permission_required" {
                .hidden
            } else {
                .off
            }
        canSeeRecordings = bootstrap.permissions.contains("devices.cameras.recordings.view")
    }
}
