import Foundation
import ServiceRadarCore

/// The live part of an installation. It gives one relay to all who ask for the same camera, and records what no
/// correct app does in `violations`.
@MainActor final class FakeCameraServer: HTTPTransport {
    struct Relay {
        let camera: String
        var isOpen = true
        var questions = 0
        /// Whether each viewer is open.
        var viewers: [Bool] = []
    }

    /// The most that a phone may have open.
    static let most = 4
    static let opening = "POST /api/camera-relay-sessions"

    private(set) var violations: [String] = []
    private(set) var relays: [Relay] = []
    /// Every request, such as "POST /api/camera-relay-sessions".
    private(set) var sent: [String] = []
    private(set) var bodies: [JSONValue] = []
    private(set) var unanswered = 0

    /// How many sessions the user may have. Nil for a server without a budget.
    var limit: Int?
    /// A relay is ready after this many questions.
    var questionsUntilReady = 0
    /// Answers in place of the server.
    var instead: (_ request: String) -> Result<HTTPResponse, TransportError>? = { _ in nil }

    /// Keeps the next answers until `letGo`.
    var isHolding = false
    private var held: [CheckedContinuation<Void, Never>] = []

    var open: Int { relays.count(where: \.isOpen) }

    /// Lets one answer arrive, before others that are older.
    func letGo(_ index: Int) {
        if !held.isEmpty { held.remove(at: index % held.count).resume() }
    }

    func letGo() {
        isHolding = false
        for answer in held { answer.resume() }
        held = []
    }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        unanswered += 1
        defer { unanswered -= 1 }
        let name = "\(request.method.rawValue) \(request.url.path)"
        let body = request.body.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        sent.append(name)
        if let body { bodies.append(body) }
        let result = instead(name) ?? .success(answer(request.method, request.url.path, body))
        if isHolding { await withCheckedContinuation { held.append($0) } }
        return try result.get()
    }

    private func answer(_ method: HTTPRequest.Method, _ path: String, _ body: JSONValue?) -> HTTPResponse {
        if path == "/api/camera-live-budget" { return budget() }
        let parts = path.split(separator: "/").dropFirst(2).map(String.init)
        guard let relay = parts.first.flatMap(Self.number) else { return openRelay(body) }
        let viewer = parts.count > 3 ? Self.number(parts[3]) : nil
        switch (method, viewer) {
        case (.get, nil): return .json(200, session(relay))
        case (.post, nil): return parts[1] == "close" ? close(relay) : addViewer(to: relay)
        case (.get, _): return .json(200, #"{"data":{"ice_gathering_state":"complete"}}"#)
        case (.delete, let viewer?): return close(viewer, of: relay)
        default: return .json(200, "{}")
        }
    }

    /// "relay-3" is 3.
    private static func number(_ id: String) -> Int? { id.split(separator: "-").last.flatMap { Int($0) } }

    private func budget() -> HTTPResponse {
        guard let limit else { return .json(404, #"{"error":"not_found"}"#) }
        return .json(200, #"{"data":{"limit":\#(limit),"in_use":\#(open),"available":\#(max(limit - open, 0))}}"#)
    }

    private func openRelay(_ body: JSONValue?) -> HTTPResponse {
        guard case .object(let fields)? = body, case .string(let camera)? = fields["camera_source_id"] else {
            return .json(422, "{}")
        }
        if relays.contains(where: { $0.isOpen && $0.camera == camera }) { violations.append("\(camera) opened twice") }
        relays.append(Relay(camera: camera))
        if open > min(limit ?? .max, Self.most) { violations.append("\(open) relays are open") }
        return .json(201, session(relays.count - 1))
    }

    private func session(_ relay: Int) -> String {
        let state =
            if !relays[relay].isOpen {
                "closed"
            } else if relays[relay].questions < questionsUntilReady {
                "pending"
            } else {
                "ready"
            }
        relays[relay].questions += 1
        return #"{"data":{"id":"relay-\#(relay)","playback_state":"\#(state)","webrtc_enabled":true}}"#
    }

    private func addViewer(to relay: Int) -> HTTPResponse {
        if !relays[relay].isOpen { violations.append("a viewer for a closed relay") }
        relays[relay].viewers.append(true)
        return .json(
            201,
            """
            {"data":{"viewer_session_id":"viewer-\(relays[relay].viewers.count - 1)","offer_sdp":"v=0",
             "ice_servers":[],"remote_ice_candidates":[],"ice_gathering_state":"gathering"}}
            """)
    }

    private func close(_ viewer: Int, of relay: Int) -> HTTPResponse {
        if !relays[relay].viewers[viewer] { violations.append("a viewer closed twice") }
        relays[relay].viewers[viewer] = false
        return .json(200, "{}")
    }

    private func close(_ relay: Int) -> HTTPResponse {
        if !relays[relay].isOpen { violations.append("\(relays[relay].camera) closed twice") }
        if relays[relay].viewers.contains(true) { violations.append("a relay closed before its viewer") }
        relays[relay].isOpen = false
        return .json(200, "{}")
    }
}

extension HTTPResponse {
    static func json(_ status: Int, _ text: String, headers: [String: String] = [:]) -> HTTPResponse {
        HTTPResponse(status: status, headers: headers, body: Data(text.utf8))
    }
}
