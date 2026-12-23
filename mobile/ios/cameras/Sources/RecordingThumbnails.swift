import Foundation
import Observation
import ServiceRadarCore

/// A small picture of the recordings while the user moves over the timeline.
@MainActor @Observable
public final class RecordingThumbnails {
    private static let mostKept = 60

    /// A JPEG file. Nil when there is none, or none yet.
    public private(set) var picture: Data?

    @ObservationIgnored private let camera: String
    @ObservationIgnored private let api: CamerasAPI
    /// Nil for a block that has no picture.
    @ObservationIgnored private var known: [String: Data?] = [:]
    @ObservationIgnored private var wanted: String?
    @ObservationIgnored private var isAsking = false

    init(_ camera: String, api: CamerasAPI) {
        self.camera = camera
        self.api = api
    }

    /// Shows a time. Asks for one picture after the other, and leaves out what the user has passed meanwhile.
    public func show(_ time: Date, in recorded: RecordedTime) {
        wanted = recorded.block(at: time)
        guard let wanted else {
            picture = nil
            return
        }
        // Until the new one is here, the last one stays. It is from close by.
        if let picture = known[wanted] { self.picture = picture } else { ask() }
    }

    /// The user has let go of the timeline.
    public func hide() {
        wanted = nil
        picture = nil
    }

    private func ask() {
        guard !isAsking, let block = wanted, known[block] == nil else { return }
        isAsking = true
        let (api, camera) = (api, camera)
        Task {
            let picture: Data?
            do throws(APIError) { picture = try await api.thumbnail(of: block, camera: camera) } catch {
                picture = nil
            }
            isAsking = false
            if known.count >= Self.mostKept { known = [:] }
            known[block] = .some(picture)
            if wanted == block { self.picture = picture } else { ask() }
        }
    }
}
