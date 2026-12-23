import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// The size of a picture on the screen, in pixels.
public struct PixelSize: Equatable, Encodable, Sendable {
    /// What a metered network gets at most.
    static let metered = PixelSize(width: 640, height: 360)

    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// The same shape, no larger than `size`.
    func fitted(into size: PixelSize) -> PixelSize {
        guard width > size.width || height > size.height else { return self }
        // In whole numbers, so that a full side stays exact.
        return width * size.height >= height * size.width
            ? PixelSize(width: size.width, height: max(height * size.width / width, 1))
            : PixelSize(width: max(width * size.height / height, 1), height: size.height)
    }
}

/// How many live cameras the user may still open, on all of their devices.
struct LiveBudget: ServerDocument, Equatable {
    let available: Int

    private enum CodingKeys: CodingKey { case data }
    private struct Fields: Decodable { let available: Int }

    init(from decoder: any Decoder) throws {
        available = try decoder.container(keyedBy: CodingKeys.self).decode(Fields.self, forKey: .data).available
    }
}

/// The installation's connection to a camera.
struct Relay: ServerDocument, Equatable {
    enum State: String, OpenEnum {
        /// One that the app does not know counts as this. An app that waits gives up after a while.
        case pending
        case ready, closing, closed, failed

        static let fallback = pending
    }

    let id: String
    let state: State
    /// False when live view is turned off on the installation.
    let hasLiveView: Bool
    /// A code.
    let failure: String?

    private enum CodingKeys: CodingKey { case data }
    private struct Fields: Decodable {
        let id: String
        let playbackState: State
        let webrtcEnabled: Bool?
        let failureReason: String?
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self).decode(Fields.self, forKey: .data)
        id = fields.id
        state = fields.playbackState
        hasLiveView = fields.webrtcEnabled ?? true
        failure = fields.failureReason
    }
}

/// A new viewer of a relay, with the server's offer.
struct Viewer: ServerDocument, Equatable {
    let id: String
    let offer: String
    let iceServers: [IceServer]
    let remote: RemoteCandidates

    private enum CodingKeys: CodingKey { case data }
    private struct Fields: Decodable {
        let viewerSessionId: String
        let offerSdp: String
        let iceServers: LenientList<Server>?
    }
    private struct Server: Decodable {
        let urls: LenientList<String>
        let username: String?
        let credential: String?
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self).decode(Fields.self, forKey: .data)
        id = fields.viewerSessionId
        offer = fields.offerSdp
        iceServers = (fields.iceServers?.wrappedValue ?? []).compactMap { server in
            // WebRTC takes no others, and may connect without them.
            let urls = server.urls.wrappedValue.filter { url in
                url.utf8.allSatisfy { (33...126).contains($0) }
                    && ["stun:", "stuns:", "turn:", "turns:"].contains { url.hasPrefix($0) }
            }
            return urls.isEmpty
                ? nil : IceServer(urls: urls, username: server.username, credential: server.credential)
        }
        remote = try RemoteCandidates(from: decoder)
    }
}

/// The server's addresses that are known so far.
struct RemoteCandidates: ServerDocument, Equatable {
    let candidates: [IceCandidate]
    /// There will be no more.
    let isComplete: Bool

    private enum CodingKeys: CodingKey { case data }
    private struct Fields: Decodable {
        let remoteIceCandidates: LenientList<IceCandidate>?
        let iceGatheringState: String?
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self).decode(Fields.self, forKey: .data)
        candidates = (fields.remoteIceCandidates?.wrappedValue ?? []).filter { !$0.candidate.isEmpty }
        isComplete = fields.iceGatheringState == "complete"
    }
}
