import Foundation

/// The stub server that `open_installation.py` started. See `mobile/stubserver/stub_server.py`.
enum StubServer {
    struct Fault: Encodable {
        let path: String
        /// Holds the answer back until `release`.
        var hold: Bool?
        var status: Int?
        var retryAfter: Int?
        var times: Int?
    }

    /// What the app has asked. Only a request to /api/ has a body here.
    struct Request: Decodable {
        /// The names that the tests look for.
        struct Body: Decodable {
            // Of a query.
            let query: String?
            let cursor: String?
            // Of an action on an alert.
            let duration: String?
            // Of a panel.
            let variables: [String: String]?
            let time: String?
        }

        let path: String
        let body: Body?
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
    /// The start of the path of every tile, and the path of a fault for all of them.
    static let tiles = "/tiles/"
    static let home = dashboards + "/authored/00000000-0000-4000-8000-000000000002"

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

    /// Gives the installation StarRocks, and with it flows, until a reset.
    static func addStarRocks() throws { try send("POST", "starrocks", Data("{}".utf8)) }

    /// From the oldest to the newest since the last reset.
    static func requests() throws -> [Request] {
        try JSONDecoder().decode(Requests.self, from: try send("GET", "requests")).requests
    }

    /// Answers what it holds, and holds nothing any more.
    static func release() throws { try send("POST", "release", Data("{}".utf8)) }

    static func add(_ fault: Fault) throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        try send("POST", "faults", try encoder.encode(fault))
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
