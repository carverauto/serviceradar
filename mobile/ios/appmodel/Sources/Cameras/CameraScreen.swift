import Foundation
import Observation
import ServiceRadarCameras
import ServiceRadarDashboards
import ServiceRadarExplore

/// What the screen of a camera shows below its name. The user sees one at a time.
public enum CameraPart: Sendable {
    case live
    case recordings

    public var title: String {
        switch self {
        case .live: "Live"
        case .recordings: "Recordings"
        }
    }
}

/// A camera with its live picture and its recordings.
@MainActor @Observable
public final class CameraScreen: ScreenModel {
    public let id: String
    /// Nil without the permission for it.
    public let live: LiveCamera?
    /// Nil without the permission for them.
    public let recordings: Recordings?
    /// The one that the user sees. Nil when they may see none.
    public private(set) var part: CameraPart?

    @ObservationIgnored private let camera: ExploreRow
    @ObservationIgnored private let source: CameraSource
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var showsDay = false
    /// Goes up each time the user comes to the screen.
    @ObservationIgnored private var visits = 0

    init(_ id: String, row: ExploreRow, access: CameraAccess, source: CameraSource) {
        self.id = id
        camera = row
        self.source = source
        live = access.live == .hidden ? nil : LiveCamera(id, isOff: access.live == .off, sessions: source.live)
        recordings =
            access.canSeeRecordings
            ? Recordings(
                id, on: RecordingDay(containing: source.now(), zone: .current), api: source.api, media: source.media,
                time: source.time, now: source.now) : nil
        part = parts.first
    }

    /// The camera as its list shows it.
    public var row: RowView { camera.row }
    public var title: String { row.title }

    /// As the list had it.
    public func state(_ context: RowContext) -> CameraState { CameraState(camera.source, context) }

    public var parts: [CameraPart] {
        [live == nil ? nil : .live, recordings == nil ? nil : .recordings].compactMap(\.self)
    }

    /// Stands in for the live picture until that is here. Nil while there is one, and until the first answer.
    public var still: CameraStill? {
        live?.state == .live ? nil : source.stills.still(of: id)?.above(live?.state.message)
    }

    /// Goes to another part. What the user no longer sees ends.
    public func show(_ part: CameraPart) {
        guard parts.contains(part), part != self.part else { return }
        end()
        self.part = part
        if isVisible { begin() }
    }

    /// The page has the day of the recordings also below the live picture.
    public func showDay() {
        showsDay = true
        recordings?.timeline.show()
    }

    /// Shows the live picture or the recordings until the calling task is cancelled. For use while the screen is
    /// visible.
    public func keepOpen() async {
        visits += 1
        let visit = visits
        isVisible = true
        source.appeared(self)
        begin()
        await everySecond(source.time) {
            if source.isSuspended { return }
            if part == .recordings { recordings?.follow() } else if showsDay { recordings?.refreshDay() }
            // The still is not seen with the others.
            if part == .recordings || live?.state == .live {
                source.stills.leave(self)
            } else {
                source.stills.want([id], on: self)
            }
        }
        // The user may be back already.
        if visit == visits { leave() }
    }

    /// The user leaves the screen. Does nothing the second time.
    func leave() {
        guard isVisible else { return }
        isVisible = false
        source.disappeared(self)
        source.stills.leave(self)
        end()
    }

    func suspend() {
        live?.suspend()
        recordings?.pause()
    }

    private func begin() {
        switch part {
        case .live: live?.start()
        case .recordings: recordings?.show()
        case nil: break
        }
    }

    private func end() {
        switch part {
        case .live: live?.stop()
        case .recordings: recordings?.close()
        case nil: break
        }
    }
}
