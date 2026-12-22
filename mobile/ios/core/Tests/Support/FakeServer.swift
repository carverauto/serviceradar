import Foundation
import ServiceRadarCore

/// An installation that follows the server's rules for tokens:
/// - a refresh token works once;
/// - the token before it works again for 60 seconds while its successor is unused, and
///   that retry replaces the successor;
/// - any other use of a spent token ends the grant.
///
/// It also records what a correct app never does.
actor FakeServer: HTTPTransport {
    static let accessLifetime: TimeInterval = 3600

    enum Fault: CaseIterable {
        /// The request never arrives.
        case offline
        /// The server does the work, and the answer is lost.
        case responseLost
        case slowDown
        case unavailable
    }

    private struct RefreshToken {
        var spentAt: Date?
        var successor: String?
        /// The app received it and was able to store it.
        var isDelivered = false
    }

    private let clock: TestClock
    private let store: MemoryStore
    private var issued = 0
    private var accessTokens: [String: Date] = [:]
    private var refreshTokens: [String: RefreshToken] = [:]
    private var faults: [Fault] = []
    private var refreshesInFlight = 0
    private var paused: CheckedContinuation<Void, Never>?
    private var pausesRefresh = false

    private(set) var isRevoked = false
    private(set) var hasSaidInvalidGrant = false
    private(set) var refreshRequests = 0
    private(set) var apiRequests = 0
    private(set) var violations: [String] = []

    init(clock: TestClock, store: MemoryStore) {
        self.clock = clock
        self.store = store
    }

    /// Tokens as a finished sign-in leaves them.
    func signIn() throws {
        try store.save(issueTokens())
    }

    /// The next requests fail this way, one each.
    func inject(_ fault: Fault) { faults.append(fault) }
    var hasPendingFaults: Bool { !faults.isEmpty }
    func revokeGrant() { isRevoked = true }
    func rejectAccessTokens() { accessTokens = [:] }

    /// Holds the next refresh until `resumeRefresh`.
    func pauseRefresh() { pausesRefresh = true }
    var hasPausedRefresh: Bool { paused != nil }
    func resumeRefresh() {
        pausesRefresh = false
        paused?.resume()
        paused = nil
    }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        // Gives the other callers a chance to run at each point a network would.
        for _ in 0..<3 { await Task.yield() }
        let fault = faults.isEmpty ? nil : faults.removeFirst()
        switch fault {
        case .offline: throw .offline
        case .slowDown: return HTTPResponse(status: 429, headers: ["Retry-After": "7"], body: Self.error("slow_down"))
        case .unavailable: return HTTPResponse(status: 503, body: Self.error("temporarily_unavailable"))
        case .responseLost, nil: break
        }

        let response: HTTPResponse
        switch request.url.path {
        case "/oauth/token": response = await refresh(request, isDelivered: fault == nil)
        case "/oauth/revoke": response = revoke(request)
        case "/api/mobile/v1/bootstrap": response = bootstrap(request)
        default: response = HTTPResponse(status: 404)
        }
        for _ in 0..<3 { await Task.yield() }
        if fault == .responseLost { throw .offline }
        return response
    }

    private func refresh(_ request: HTTPRequest, isDelivered: Bool) async -> HTTPResponse {
        refreshRequests += 1
        refreshesInFlight += 1
        defer { refreshesInFlight -= 1 }
        if refreshesInFlight > 1 { violations.append("two refreshes at once") }
        if pausesRefresh { await withCheckedContinuation { paused = $0 } }
        for _ in 0..<3 { await Task.yield() }

        guard let presented = fields(request)["refresh_token"], let token = refreshTokens[presented], !isRevoked else {
            return invalidGrant()
        }
        guard let spentAt = token.spentAt else {
            let pair = issueTokens(isDelivered: isDelivered)
            refreshTokens[presented] = RefreshToken(spentAt: clock.now, successor: pair.refreshToken)
            return answer(pair)
        }

        guard let successor = token.successor, let next = refreshTokens[successor] else {
            violations.append("used a refresh token replaced more than one step back")
            return invalidGrant()
        }
        if next.isDelivered || store.hasSaved(successor) {
            violations.append("used a spent refresh token while holding its successor")
        }
        guard next.spentAt == nil, clock.now.timeIntervalSince(spentAt) <= 60 else { return invalidGrant() }
        let pair = issueTokens(isDelivered: isDelivered)
        refreshTokens[successor] = RefreshToken(spentAt: clock.now)
        refreshTokens[presented]?.successor = pair.refreshToken
        return answer(pair)
    }

    private func revoke(_ request: HTTPRequest) -> HTTPResponse {
        if let token = fields(request)["token"], refreshTokens[token] != nil { isRevoked = true }
        return HTTPResponse(status: 200)
    }

    private func bootstrap(_ request: HTTPRequest) -> HTTPResponse {
        apiRequests += 1
        let token = String(request.headers["Authorization", default: ""].dropFirst("Bearer ".count))
        if !store.hasSaved(token) { violations.append("used an access token before storing it") }
        guard !isRevoked, let expiry = accessTokens[token], clock.now < expiry else { return HTTPResponse(status: 401) }
        let body = #"{"api_level":1,"user":{},"permissions":[],"features":[],"home_dashboard":null}"#
        return HTTPResponse(status: 200, body: Data(body.utf8))
    }

    private func issueTokens(isDelivered: Bool = true) -> TokenPair {
        issued += 1
        let expiry = clock.now + Self.accessLifetime
        accessTokens["access-\(issued)"] = expiry
        refreshTokens["refresh-\(issued)"] = RefreshToken(isDelivered: isDelivered && store.isAvailable)
        return TokenPair(accessToken: "access-\(issued)", refreshToken: "refresh-\(issued)", expiresAt: expiry)
    }

    private func answer(_ pair: TokenPair) -> HTTPResponse {
        let body = """
            {"access_token":"\(pair.accessToken)","token_type":"Bearer","expires_in":\(Int(Self.accessLifetime)),
             "refresh_token":"\(pair.refreshToken ?? "")","scope":"mobile"}
            """
        return HTTPResponse(status: 200, body: Data(body.utf8))
    }

    private func invalidGrant() -> HTTPResponse {
        isRevoked = true
        hasSaidInvalidGrant = true
        return HTTPResponse(status: 400, body: Self.error("invalid_grant"))
    }

    private func fields(_ request: HTTPRequest) -> [String: String] {
        (try? formFields(String(decoding: request.body ?? Data(), as: UTF8.self))) ?? [:]
    }

    private static func error(_ code: String) -> Data { Data(#"{"error":"\#(code)"}"#.utf8) }
}
