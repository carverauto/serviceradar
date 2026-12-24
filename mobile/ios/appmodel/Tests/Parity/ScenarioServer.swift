import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import ServiceRadarExplore

/// Gives the answers of a scenario and remembers what the app sent.
@MainActor final class ScenarioServer: HTTPTransport {
    private var answers: [String: JSONValue] = [:]
    private var sent: [JSONValue] = []
    /// The user leaves the app for so many seconds before an answer arrives.
    var whileAnswering: @MainActor (Int) -> Void = { _ in }
    /// What the scenario did not foresee.
    private(set) var problems: [String] = []

    func change(_ answers: [String: JSONValue]) { self.answers.merge(answers) { _, new in new } }

    /// The requests since the last call.
    func takeSent() -> [JSONValue] {
        defer { sent = [] }
        return sent
    }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        let name = "\(request.method.rawValue) \(request.url.path)"
        let query = Self.query(request)
        sent.append(query ?? describe(request, name))
        let entity = (try? text(query.map(object)?["text"])).flatMap(SRQLText.entity)
        guard let answer = entity.flatMap({ answers["\(name) in:\($0)"] }) ?? answers[name] else {
            problems.append("no answer for \(name)")
            throw .failed
        }
        if case .object(let fields) = answer, case .integer(let seconds)? = fields["leave"] {
            whileAnswering(Int(seconds))
        }
        if case .object(let fields) = answer, fields["failure"] == .string("given_up") {
            let (silence, line) = AsyncStream<Void>.makeStream()
            // Ends only when the app gives the request up.
            for await _ in silence {}
            line.finish()
            throw .cancelled
        }
        let response: Result<HTTPResponse, TransportError>
        do { response = try Self.response(answer) } catch {
            problems.append("\(name): \(error)")
            throw .failed
        }
        return try response.get()
    }

    /// A query as its text and the place where the page starts. Nil for all other requests.
    private static func query(_ request: HTTPRequest) -> JSONValue? {
        guard request.url.path == "/api/query",
            case .object(let body)? = try? JSONDecoder().decode(JSONValue.self, from: request.body ?? Data())
        else { return nil }
        var fields = ["request": JSONValue.string("POST /api/query"), "text": body["query"] ?? .null]
        if let cursor = body["cursor"], cursor != .null { fields["cursor"] = cursor }
        return .object(fields)
    }

    private func describe(_ request: HTTPRequest, _ name: String) -> JSONValue {
        var fields = ["request": JSONValue.string(name)]
        if let query = request.url.query(percentEncoded: true) { fields["query"] = Self.decodeForm(query) }
        guard let body = request.body else { return .object(fields) }
        if request.headers["Content-Type"] == "application/json" {
            fields["json"] = try? JSONDecoder().decode(JSONValue.self, from: body)
        } else {
            fields["form"] = Self.decodeForm(String(decoding: body, as: UTF8.self))
        }
        return .object(fields)
    }

    /// Without the code verifier, which is random.
    private static func decodeForm(_ encoded: String) -> JSONValue {
        let items = URLComponents(string: "?" + encoded)?.queryItems ?? []
        let pairs = items.filter { $0.name != "code_verifier" }.map { ($0.name, JSONValue.string($0.value ?? "")) }
        return .object(Dictionary(pairs) { first, _ in first })
    }

    private static func response(_ answer: JSONValue) throws -> Result<HTTPResponse, TransportError> {
        let fields = try object(answer)
        var status = 200
        if case .integer(let value) = fields["status"] { status = Int(value) }
        let body: Data
        switch fields.keys.filter({ $0 != "status" && $0 != "leave" }) {
        case ["failure"]:
            switch try text(fields["failure"]) {
            case "offline": return .failure(.offline)
            case "untrusted_certificate": return .failure(.untrustedCertificate)
            case let unknown: throw ScenarioError("unknown failure \(unknown)")
            }
        case ["file"]: body = try Data(contentsOf: contract(try text(fields["file"])))
        case ["text"]: body = Data(try text(fields["text"]).utf8)
        case ["json"]: body = try encode(fields["json"] ?? .null)
        case let keys: throw ScenarioError("unknown answer \(keys)")
        }
        return .success(HTTPResponse(status: status, body: body))
    }

    private static func encode(_ value: JSONValue) throws -> Data {
        try JSONSerialization.data(withJSONObject: plain(value), options: .fragmentsAllowed)
    }

    private static func plain(_ value: JSONValue) -> Any {
        switch value {
        case .null: NSNull()
        case .bool(let value): value
        case .integer(let value): value
        case .number(let value): value
        case .string(let value): value
        case .array(let items): items.map(plain)
        case .object(let fields): fields.mapValues(plain)
        }
    }
}

/// The user in front of the system browser.
@MainActor final class ScenarioBrowser: SignInBrowser {
    /// What the user does on the next page: `approve`, `refuse` or `close`.
    var answer = "close"
    /// What happens before the user does it.
    var whileOpen: @MainActor () -> Void = {}
    private var codes = 0

    func open(_ url: URL) async throws -> String? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let state = items.first { $0.name == "state" }?.value ?? ""
        let callback = "com.serviceradar.mobile:/oauth/callback?state=\(state)"
        whileOpen()
        switch answer {
        case "approve":
            codes += 1
            return "\(callback)&code=code-\(codes)"
        case "refuse": return "\(callback)&error=access_denied"
        case "close": return nil
        default: throw ScenarioError("unknown browser answer \(answer)")
        }
    }
}
