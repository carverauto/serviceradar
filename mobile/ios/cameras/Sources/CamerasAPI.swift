import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// Why a request for live view did not work.
enum LiveFailure: Error, Equatable {
    case request(APIError)
    case refused(LiveRefusal)
}

/// An answer that is not a success. `error` is a code, and `message` a text for the user.
struct LiveRefusal: Decodable, Equatable {
    var status = 0
    let error: String?
    let message: String?

    private enum CodingKeys: CodingKey { case error, message }

    init(_ response: HTTPResponse) {
        let read = try? JSONDecoder().decode(Self.self, from: response.body)
        status = response.status
        error = read?.error
        message = read?.message
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        error = try? container.decode(String.self, forKey: .error)
        message = try? container.decode(String.self, forKey: .message)
    }
}

/// The requests for the cameras of one installation.
public struct CamerasAPI: Sendable {
    /// The server takes no more at once.
    static let mostCandidates = 32
    private static let stillBytes = 4 * 1024 * 1024
    private static let relays = "/api/camera-relay-sessions"

    private let requests: Requests
    private let address: InstallationAddress

    /// Calls `onSessionEnded` before a request ends with `APIError.sessionEnded`.
    public init(
        client: APIClient, address: InstallationAddress, onSessionEnded: @escaping @Sendable () -> Void = {}
    ) {
        requests = Requests(client: client, onSessionEnded: onSessionEnded)
        self.address = address
    }

    // MARK: Pictures

    /// The newest still of a camera, or the reason why there is none.
    func still(of camera: String) async throws(APIError) -> HTTPResponse {
        try await requests.response(
            .get, "/api/cameras/\(Requests.segment(camera))/snapshot", type: "image/jpeg",
            maximumBytes: Self.stillBytes)
    }

    /// A small picture of a recorded block.
    func thumbnail(of block: String, camera: String) async throws(APIError) -> Data {
        let path = "/api/cameras/\(try Requests.segment(camera))/timeline/thumbnails/block/"
        return try await requests.response(
            .get, path + Requests.segment(block), type: "image/jpeg", maximumBytes: Self.stillBytes
        ).successBody()
    }

    // MARK: Live

    /// Nil when the server has no budget.
    func liveBudget() async throws(LiveFailure) -> LiveBudget? {
        do throws(LiveFailure) {
            return try LiveBudget.read(await live(.get, "/api/camera-live-budget", isMarked: false))
        } catch {
            if case .refused(let refusal) = error, refusal.status == 404 { return nil }
            throw error
        }
    }

    func openRelay(to camera: String, tile: PixelSize) async throws(LiveFailure) -> Relay {
        try Relay.read(await live(.post, Self.relays, RelayRequest(cameraSourceID: camera, tile: tile)))
    }

    func relay(_ id: String) async throws(LiveFailure) -> Relay {
        try Relay.read(await live(.get, Self.path(relay: id)))
    }

    func closeRelay(_ id: String) async throws(LiveFailure) {
        _ = try await live(.post, Self.path(relay: id) + "/close", Nothing())
    }

    func openViewer(of relay: String) async throws(LiveFailure) -> Viewer {
        try Viewer.read(await live(.post, Self.path(relay: relay) + "/webrtc/session", Nothing()))
    }

    func send(answer sdp: String, to viewer: String, of relay: String) async throws(LiveFailure) {
        _ = try await live(.post, Self.path(viewer: viewer, of: relay) + "/answer", ["sdp": sdp])
    }

    /// At most `mostCandidates`.
    func send(candidates: [IceCandidate], to viewer: String, of relay: String) async throws(LiveFailure) {
        _ = try await live(
            .post, Self.path(viewer: viewer, of: relay) + "/candidates", ["candidates": candidates])
    }

    func remoteCandidates(for viewer: String, of relay: String) async throws(LiveFailure) -> RemoteCandidates {
        try RemoteCandidates.read(await live(.get, Self.path(viewer: viewer, of: relay)))
    }

    func closeViewer(_ viewer: String, of relay: String) async throws(LiveFailure) {
        _ = try await live(.delete, Self.path(viewer: viewer, of: relay))
    }

    private func live(
        _ method: HTTPRequest.Method, _ path: String, _ json: (any Encodable & Sendable)? = nil, isMarked: Bool = true
    ) async throws(LiveFailure) -> Data {
        let body = json.flatMap { try? JSONEncoder().encode($0) }
        let answer = await LiveRequest.$isSet.withValue(isMarked) { () async -> Result<HTTPResponse, APIError> in
            do throws(APIError) { return .success(try await requests.response(method, path, body: body)) } catch {
                return .failure(error)
            }
        }
        let response: HTTPResponse
        do throws(APIError) { response = try answer.get() } catch { throw .request(error) }
        guard (200..<300).contains(response.status) else { throw .refused(LiveRefusal(response)) }
        return response.body
    }

    private static func path(relay: String) throws(LiveFailure) -> String {
        do throws(APIError) { return "\(relays)/\(try Requests.segment(relay))" } catch { throw .request(error) }
    }

    private static func path(viewer: String, of relay: String) throws(LiveFailure) -> String {
        do throws(APIError) {
            return "\(relays)/\(try Requests.segment(relay))/webrtc/session/\(try Requests.segment(viewer))"
        } catch { throw .request(error) }
    }

    private struct Nothing: Encodable {}

    private struct RelayRequest: Encodable {
        let cameraSourceID: String
        let tile: PixelSize

        private enum CodingKeys: String, CodingKey {
            case cameraSourceID = "camera_source_id"
            case tile
        }
    }

    // MARK: Recordings

    func timeline(of camera: String, _ day: Range<Date>) async throws(APIError) -> RecordedTime {
        let query = ["from_us": "\(day.lowerBound.micros)", "to_us": "\(day.upperBound.micros)"]
        let path = "/api/cameras/\(try Requests.segment(camera))/timeline"
        return try RecordedTime(document: await requests.get(path, query: query)).within(day)
    }

    /// Asks for a ticket to play a part of the recordings.
    func playback(of camera: String, _ window: RecordedTime.Window) async throws(APIError) -> Playback {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try? encoder.encode(
            PlaybackRequest(
                fromUs: window.time.lowerBound.micros, toUs: window.time.upperBound.micros,
                streamProfileId: window.profile))
        let path = "/api/mobile/v1/cameras/\(try Requests.segment(camera))/playback"
        let response = try await requests.response(.post, path, body: body)
        return try Playback(document: response.successBody(), at: address)
    }

    private struct PlaybackRequest: Encodable {
        let fromUs: Int64
        let toUs: Int64
        let streamProfileId: String?
    }
}

/// Permission to play a part of the recordings of one camera for some minutes.
struct Playback: Equatable, Sendable {
    /// With the ticket in it, which no log may have.
    let playlist: URL
    let start: Date

    init(document: Data, at address: InstallationAddress) throws(APIError) {
        let data = try Document(document: document).data
        guard let playlist = address.pageURL(data.playlistPath) else { throw .unexpected(status: nil) }
        self.playlist = playlist
        start = Date(micros: data.fromUs)
    }

    private struct Document: ServerDocument {
        struct Fields: Decodable {
            let playlistPath: String
            let fromUs: Int64
        }
        let data: Fields
    }
}

extension ServerDocument {
    fileprivate static func read(_ document: Data) throws(LiveFailure) -> Self {
        do throws(APIError) { return try Self(document: document) } catch { throw .request(error) }
    }
}

extension Date {
    init(micros: Int64) { self.init(timeIntervalSince1970: Double(micros) / 1e6) }

    /// The server counts time in microseconds.
    var micros: Int64 { Int64(exactly: (timeIntervalSince1970 * 1e6).rounded()) ?? .max }
}
