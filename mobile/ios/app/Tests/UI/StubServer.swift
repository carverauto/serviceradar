import Foundation

/// The stub server that `open_installation.py` started. See `mobile/stubserver/stub_server.py`.
enum StubServer {
    struct Fault: Encodable {
        let path: String
        let status: Int
        var retryAfter: Int?
        var times: Int?
    }

    private struct Refused: Error {
        let status: Int
    }

    static let address = "localhost:8443"
    /// The same server under a second name, which the app takes for another installation.
    static let otherAddress = "127.0.0.1:8443"
    /// Nothing listens there.
    static let deadAddress = "localhost:9"

    static let dashboards = "/api/mobile/v1/dashboards"
    static let home = dashboards + "/authored/00000000-0000-4000-8000-000000000002"

    /// Ends every session, and forgets the faults and favorites.
    static func reset() throws { try post("reset", Data("{}".utf8)) }

    static func add(_ fault: Fault) throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        try post("faults", try encoder.encode(fault))
    }

    /// Waits for the answer, because a failure cannot end a test that is asynchronous.
    private static func post(_ command: String, _ body: Data) throws {
        var request = URLRequest(url: URL(string: "https://\(address)/_stub/\(command)")!)
        request.httpMethod = "POST"
        request.httpBody = body
        let answered = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var answer: (status: Int?, error: (any Error)?) = (nil, nil)
        URLSession.shared.dataTask(with: request) { _, response, error in
            answer = ((response as? HTTPURLResponse)?.statusCode, error)
            answered.signal()
        }.resume()
        answered.wait()
        guard answer.status == 200 else { throw answer.error ?? Refused(status: answer.status ?? 0) }
    }
}
