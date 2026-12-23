import Foundation

/// The stub server that `open_installation.py` started. See `mobile/stubserver/stub_server.py`.
enum StubServer {
    struct Fault: Encodable {
        let path: String
        let status: Int
        var retryAfter: Int?
        var times: Int?
    }

    /// What the app has asked. Only a request to /api/ has a body here.
    struct Request: Decodable {
        /// The names that the tests look for.
        struct Body: Decodable {
            let query: String?
            let cursor: String?
            let duration: String?
        }

        let method: String
        let path: String
        let body: Body?
    }

    /// A live session of the app, or a viewer in it.
    struct LiveSession: Decodable {
        struct Viewer: Decodable {
            let open: Bool
            let closes: Int
        }

        let open: Bool
        let closes: Int
        let viewers: [Viewer]

        /// The app has got as far as it can here.
        var isWatched: Bool { viewers.contains(where: \.open) }
        /// The app closed all of it, each part once.
        var isClosed: Bool { !open && closes == 1 && viewers.allSatisfy { !$0.open && $0.closes == 1 } }
    }

    struct LiveView: Encodable {
        /// Whether the installation has live view.
        var available: Bool?
    }

    private struct LiveSessions: Decodable {
        let sessions: [LiveSession]
    }

    private struct Requests: Decodable {
        let requests: [Request]
    }

    private struct Refused: Error {
        let status: Int
    }

    static let address = "localhost:8443"
    /// The same server under a second name, which the app takes for another installation.
    static let otherAddress = "127.0.0.1:8443"
    /// Nothing listens there.
    static let deadAddress = "localhost:9"

    static let bootstrap = "/api/mobile/v1/bootstrap"
    static let dashboards = "/api/mobile/v1/dashboards"
    /// Opens a live camera.
    static let live = "/api/camera-relay-sessions"
    static let home = dashboards + "/authored/00000000-0000-4000-8000-000000000002"

    /// The ID of the camera "SITE01 entrance".
    static let entrance = "00000000-0000-4000-8000-600000000001"

    /// The path of a fault for all queries of one entity, or only for the page at this cursor.
    static func queries(of entity: String, cursor: String? = nil) -> String {
        "/api/query in:\(entity)" + (cursor.map { " cursor:\($0)" } ?? "")
    }

    /// The path of an action on an alert.
    static func action(_ name: String, onAlert number: Int) -> String {
        "/api/mobile/v1/alerts/00000000-0000-4000-8000-3" + String(format: "%011d", number) + "/" + name
    }

    /// Ends every session, and forgets the faults, the favorites, the requests and what was done to alerts.
    static func reset() throws { try send("POST", "reset", Data("{}".utf8)) }

    /// Another state of the installation, with a story that the server knows. The app shows it when it asks again.
    static func tell(_ story: String) throws { try send("POST", "story", encoded(["name": story])) }

    /// How often the app sent this action for an alert.
    static func count(of action: String) throws -> Int {
        try requests().count { $0.path.hasPrefix("/api/mobile/v1/alerts/") && $0.path.hasSuffix("/" + action) }
    }

    /// Gives the installation StarRocks, and with it flows, until a reset.
    static func addStarRocks() throws { try send("POST", "starrocks", Data("{}".utf8)) }

    /// From the oldest to the newest since the last reset.
    static func requests() throws -> [Request] {
        try JSONDecoder().decode(Requests.self, from: try send("GET", "requests")).requests
    }

    static func add(_ fault: Fault) throws { try send("POST", "faults", encoded(fault)) }

    /// Every live session since the last reset, from the first one.
    static func liveSessions() throws -> [LiveSession] {
        try JSONDecoder().decode(LiveSessions.self, from: try send("GET", "live")).sessions
    }

    /// Changes what is not nil, until a reset.
    static func change(_ live: LiveView) throws { try send("POST", "live", encoded(live)) }

    static func removeCamera(_ id: String) throws {
        try send("POST", "cameras/remove", encoded(["camera_source_id": id]))
    }

    private static func encoded(_ body: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(body)
    }

    /// Waits for the answer, because a failure cannot end a test that is asynchronous.
    @discardableResult
    private static func send(_ method: String, _ command: String, _ body: Data? = nil) throws -> Data {
        var request = URLRequest(url: URL(string: "https://\(address)/_stub/\(command)")!)
        request.httpMethod = method
        request.httpBody = body
        let answered = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var answer: (content: Data?, status: Int?, error: (any Error)?) = (nil, nil, nil)
        URLSession.shared.dataTask(with: request) { content, response, error in
            answer = (content, (response as? HTTPURLResponse)?.statusCode, error)
            answered.signal()
        }.resume()
        answered.wait()
        guard answer.status == 200 else { throw answer.error ?? Refused(status: answer.status ?? 0) }
        return answer.content ?? Data()
    }
}
