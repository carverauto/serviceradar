import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The pictures that stand beside the timeline of a day, by their blocks. It asks for one after the other, and only
/// for those that the user sees.
@MainActor @Observable
public final class DayPictures {
    private static let mostKept = 60
    /// Until the next request to a busy server, when it does not say how long or asks for less.
    private static let pause: TimeInterval = 5

    /// JPEG files.
    private var known: [String: Data] = [:]
    /// Those that the server does not have.
    @ObservationIgnored private var missing: Set<String> = []
    @ObservationIgnored private var seen: [String] = []
    @ObservationIgnored private var isAsking = false
    @ObservationIgnored private var notBefore: ContinuousClock.Instant?
    @ObservationIgnored private let camera: String
    @ObservationIgnored private let api: CamerasAPI
    @ObservationIgnored private let time: ScreenTime

    init(_ camera: String, api: CamerasAPI, time: ScreenTime) {
        self.camera = camera
        self.api = api
        self.time = time
    }

    /// Nil when there is none, or none yet.
    public func picture(at time: Date, in recorded: RecordedTime) -> Data? {
        recorded.block(at: time).flatMap { known[$0] }
    }

    /// The place of a picture came into sight.
    public func see(_ time: Date, in recorded: RecordedTime) {
        guard let block = recorded.block(at: time) else { return }
        seen.append(block)
        ask()
    }

    public func leave(_ time: Date, in recorded: RecordedTime) {
        guard let block = recorded.block(at: time), let index = seen.firstIndex(of: block) else { return }
        seen.remove(at: index)
    }

    /// Asks for what is missing. To be called again each second, because a busy server wants a pause.
    func ask() {
        guard !isAsking, let block = seen.first(where: { known[$0] == nil && !missing.contains($0) }) else { return }
        if let notBefore, time.now() < notBefore { return }
        isAsking = true
        Task {
            let answer = await api.thumbnail(of: block, camera: camera)
            isAsking = false
            switch answer {
            case .response(let response): keep(try? response.successBody(), of: block)
            case .busy(let retryAfter): notBefore = time.now() + .seconds(max(retryAfter ?? 0, Self.pause))
            case .failed: missing.insert(block)
            }
            ask()
        }
    }

    private func keep(_ picture: Data?, of block: String) {
        guard let picture else {
            missing.insert(block)
            return
        }
        if known.count >= Self.mostKept { known = known.filter { seen.contains($0.key) } }
        known[block] = picture
    }
}
