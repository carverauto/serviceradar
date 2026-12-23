import Foundation
import ServiceRadarCore

/// Installations the app can reach by their host name. Tokens and answers carry the host
/// they are from, so a mix-up between two installations shows.
@MainActor final class FakeNetwork: HTTPTransport {
    enum Condition: Equatable, Sendable {
        case working
        case offline
        case untrusted
        case busy
        /// A web server that is not ServiceRadar.
        case otherProduct
        case apiLevel(Int)
        /// Sign-in is unavailable for this reason.
        case unavailable(String)
        case accessDenied
    }

    private struct Held {
        let path: String
        let answer: CheckedContinuation<Void, Never>
    }

    private var conditions: [String: Condition] = [:]
    /// Every sign-in the user agreed to, and whether it is still open on the server.
    private var grants: [String: [Bool]] = [:]
    private var held: [Held] = []
    /// While true, requests wait until the test lets them through.
    var isHolding = false {
        didSet { if !isHolding { while !held.isEmpty { deliver(0) } } }
    }
    private(set) var requestedHosts: [String] = []

    /// Listed as `id` when it is available, and as `id: reason` when it is not.
    var features = ["dashboards", "devices", "observability", "flows", "cameras"]
    var permissions: [String] = []
    var displayName: String? = "Example Operator"
    /// JSON for the user's home dashboard.
    var homeDashboard = "null"
    let dashboards = FakeDashboards()
    let explore = FakeExplore()
    let live = FakeLive()

    var heldPaths: [String] { held.map(\.path) }

    func set(_ condition: Condition, for host: String) { conditions[host] = condition }

    func consent(at host: String) -> String {
        grants[host, default: []].append(true)
        return "\(host)/\(grants[host, default: []].count - 1)"
    }

    func revokeAll(at host: String) { grants[host] = grants[host]?.map { _ in false } }
    func hasOpenGrant(at host: String) -> Bool { grants[host]?.contains(true) ?? false }

    /// Lets one waiting request through. Its answer arrives even when the app has given it up,
    /// except for tokens, which are lost then.
    func deliver(_ index: Int) {
        if held.indices.contains(index) { held.remove(at: index).answer.resume() }
    }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        let host = request.url.host() ?? ""
        requestedHosts.append(host)
        if isHolding {
            await withCheckedContinuation { held.append(Held(path: request.url.path, answer: $0)) }
        }
        let response = try response(to: request, from: host)
        guard response.body.count <= request.maximumResponseBytes else { throw .failed }
        return response
    }

    private func response(to request: HTTPRequest, from host: String) throws(TransportError) -> HTTPResponse {
        switch conditions[host] ?? .working {
        case .offline: throw .offline
        case .untrusted: throw .untrustedCertificate
        case .busy: return HTTPResponse(status: 503, headers: ["Retry-After": "30"])
        // Many sites answer every path with their whole start page.
        case .otherProduct: return HTTPResponse(status: 200, body: Data(repeating: UInt8(ascii: " "), count: 300_000))
        case let condition: return try answer(request, from: host, condition)
        }
    }

    private func answer(_ request: HTTPRequest, from host: String, _ condition: Condition) throws(TransportError)
        -> HTTPResponse
    {
        let level = if case .apiLevel(let level) = condition { level } else { 1 }
        let form =
            URLComponents(string: "?" + String(decoding: request.body ?? Data(), as: UTF8.self))?.queryItems ?? []
        func field(_ name: String) -> String { form.first { $0.name == name }?.value ?? "" }

        switch request.url.path {
        case "/.well-known/serviceradar/mobile":
            let signIn =
                if case .unavailable(let reason) = condition {
                    #"{"available":false,"reason":"\#(reason)"}"#
                } else {
                    #"{"available":true,"reason":null}"#
                }
            return Self.json(
                """
                {"product":"serviceradar","api_level":\(level),"sign_in":\(signIn),
                 "oauth":{"client_id":"serviceradar-mobile","scope":"mobile",
                 "redirect_uri":"com.serviceradar.mobile:/oauth/callback","authorization_path":"/oauth/authorize",
                 "token_path":"/oauth/token","revocation_path":"/oauth/revoke"}}
                """)
        case "/oauth/token":
            let grant = field("grant_type") == "authorization_code" ? field("code") : field("refresh_token")
            guard isOpen(grant, at: host) else { return Self.json(#"{"error":"invalid_grant"}"#, status: 400) }
            if Task.isCancelled { throw .cancelled }
            return Self.json(
                #"{"access_token":"\#(grant)","refresh_token":"\#(grant)","token_type":"Bearer","expires_in":3600}"#)
        case "/oauth/revoke":
            if let index = index(of: field("token"), at: host) { grants[host]?[index] = false }
            return HTTPResponse(status: 200)
        default:
            let token = String(request.headers["Authorization", default: ""].dropFirst("Bearer ".count))
            guard isOpen(token, at: host) else { return HTTPResponse(status: 401) }
            if condition == .accessDenied { return HTTPResponse(status: 403) }
            if request.url.path.hasPrefix(FakeDashboards.root) { return dashboards.answer(request) }
            if let answer = explore.answer(request) ?? live.answer(request, from: host) { return answer }
            return Self.json(bootstrap(level: level, host: host))
        }
    }

    private func bootstrap(level: Int, host: String) -> String {
        let entries = features.map { feature in
            let parts = feature.components(separatedBy: ": ")
            let reason = parts.count == 2 ? "\"\(parts[1])\"" : "null"
            return #"{"id":"\#(parts[0])","available":\#(parts.count == 1),"reason":\#(reason)}"#
        }
        let name = displayName.map { "\"\($0)\"" } ?? "null"
        return """
            {"api_level":\(level),"user":{"display_name":\(name),"email":"operator@\(host)"},"permissions":\(permissions),
             "features":[\(entries.joined(separator: ","))],"home_dashboard":\(homeDashboard)}
            """
    }

    private func isOpen(_ grant: String, at host: String) -> Bool {
        index(of: grant, at: host).map { grants[host]?[$0] == true } ?? false
    }

    private func index(of grant: String, at host: String) -> Int? {
        let parts = grant.split(separator: "/")
        guard parts.count == 2, parts[0] == host else { return nil }
        return Int(parts[1])
    }

    private static func json(_ text: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: Data(text.utf8))
    }
}
