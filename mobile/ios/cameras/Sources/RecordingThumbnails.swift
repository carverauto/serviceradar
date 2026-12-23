import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards

/// A small picture of the recordings while the user moves over the timeline.
@MainActor @Observable
public final class RecordingThumbnails {
    private static let mostKept = 60
    /// Until the next request to a busy server that does not say how long, in seconds.
    private static let usualPause: TimeInterval = 5
    /// Also when the server asks for less.
    private static let shortestPause: TimeInterval = 1
    private static let busyText = "The server is busy."

    /// A JPEG file. Nil when there is none, or none yet.
    public private(set) var picture: Data?
    /// Stands in place of the picture.
    public private(set) var message: String?

    @ObservationIgnored private let camera: String
    @ObservationIgnored private let api: CamerasAPI
    /// Nil for a block that has no picture.
    @ObservationIgnored private var known: [String: Data?] = [:]
    @ObservationIgnored private var wanted: String?
    @ObservationIgnored private var isAsking = false
    /// The server was busy, and gets no request before this time.
    @ObservationIgnored private var notBefore: ContinuousClock.Instant?
    @ObservationIgnored private let time: ScreenTime

    init(_ camera: String, api: CamerasAPI, time: ScreenTime) {
        self.camera = camera
        self.api = api
        self.time = time
    }

    /// Shows a time. Asks for one picture after the other, and leaves out what the user has passed meanwhile.
    public func show(_ time: Date, in recorded: RecordedTime) {
        wanted = recorded.block(at: time)
        guard let wanted else { return display(nil) }
        // Until the new one is here, the last one stays. It is from close by.
        if let picture = known[wanted] { display(picture) } else { ask() }
    }

    /// The user has let go of the timeline.
    public func hide() {
        wanted = nil
        display(nil)
    }

    private func display(_ picture: Data?, message: String? = nil) {
        self.picture = picture
        self.message = message
    }

    /// Asks for what is missing below the finger. To be called again each second, because a busy server wants a pause.
    func ask() {
        guard !isAsking, let block = wanted, known[block] == nil else { return }
        if let notBefore, time.now() < notBefore { return display(nil, message: Self.busyText) }
        isAsking = true
        let (api, camera) = (api, camera)
        Task {
            let answer = await api.thumbnail(of: block, camera: camera)
            isAsking = false
            switch answer {
            case .response(let response): keep(try? response.successBody(), of: block)
            case .busy(let retryAfter):
                notBefore = time.now() + .seconds(max(retryAfter ?? Self.usualPause, Self.shortestPause))
            case .failed: keep(nil, of: block)
            }
            ask()
        }
    }

    private func keep(_ picture: Data?, of block: String) {
        if known.count >= Self.mostKept { known = [:] }
        known[block] = .some(picture)
        if wanted == block { display(picture) }
    }
}
