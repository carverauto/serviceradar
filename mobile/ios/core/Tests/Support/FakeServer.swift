import Foundation
import ServiceRadarCore

/// An installation that follows the server's rules for tokens:
/// - a sign-in opens a grant, and consent closes the same user's grant from before;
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

    /// What a request is for. A test can hold back one kind.
    enum Kind {
        case refresh, exchange, revocation, other
    }

    private struct Grant {
        let user: Int
        var isOpen = true
        var refreshIsInFlight = false
        var noRefreshBefore: Date?
    }

    private struct RefreshToken {
        let grant: Int
        var spentAt: Date?
        var successor: String?
        /// The running app received it.
        var isDelivered = false
    }

    private struct Answer {
        let response: HTTPResponse
        var refreshToken: String?
    }

    private let clock: TestClock
    private let store: MemoryStore
    private var grants: [Grant] = []
    private var codes: [String: Int] = [:]
    private var issued = 0
    private var accessTokens: [String: (grant: Int, expiry: Date)] = [:]
    private var refreshTokens: [String: RefreshToken] = [:]
    private var faults: [Fault] = []
    private var retryAfter = 7
    private var app = 0

    private var paused: Set<Kind> = []
    private var held: [Kind: [CheckedContinuation<Void, Never>]] = [:]
    /// Nil on a fast network. Otherwise requests and answers take some ticks each way.
    private var tick: Int?
    private var legs = 0
    private var travelling: [CheckedContinuation<Void, Never>] = []

    /// The grants an app was told are over.
    private(set) var endedGrants: Set<Int> = []
    private(set) var refreshRequests = 0
    private(set) var retriesAccepted = 0
    private(set) var exchangesDuringARefresh = 0
    private(set) var apiRequests = 0
    private(set) var violations: [String] = []

    init(clock: TestClock, store: MemoryStore) {
        self.clock = clock
        self.store = store
    }

    /// Tokens as a finished sign-in leaves them. Returns the grant.
    @discardableResult
    func signIn() throws -> Int {
        let grant = open(user: 1)
        try store.save(issueTokens(grant))
        return grant
    }

    /// The user agrees in the browser.
    func consent(user: Int = 1) throws -> (grant: Int, code: AuthorizationCode) {
        let grant = open(user: user)
        codes["code-\(grant)"] = grant
        return (grant, try authorizationCode("code-\(grant)"))
    }

    func grant(of tokens: TokenPair?) -> Int? { tokens?.refreshToken.flatMap { refreshTokens[$0]?.grant } }
    /// No sign-in is left that a token could use.
    var isRevoked: Bool { !grants.contains(where: \.isOpen) }
    func revokeGrants() { for grant in grants.indices { grants[grant].isOpen = false } }
    func rejectAccessTokens() { accessTokens = [:] }

    /// The next requests fail this way, one each.
    func inject(_ fault: Fault) { faults.append(fault) }
    func clearFaults() { faults = [] }
    func setRetryAfter(_ seconds: Int) { retryAfter = seconds }

    /// Holds requests of this kind on their way to the server, until `resume`.
    func pause(_ kind: Kind) { paused.insert(kind) }
    func isHolding(_ kind: Kind) -> Bool { held[kind] != nil }
    func resume(_ kind: Kind) {
        paused.remove(kind)
        for request in held.removeValue(forKey: kind) ?? [] { request.resume() }
    }

    func slowDownNetwork() { tick = 0 }
    func advanceNetwork() {
        tick? += 1
        let waiting = travelling
        travelling = []
        for request in waiting { request.resume() }
    }

    /// The app process starts again. Connections of the one before are cut, and what it
    /// received but did not store is gone.
    func startApp() -> Int {
        app += 1
        for grant in grants.indices {
            grants[grant].refreshIsInFlight = false
            grants[grant].noRefreshBefore = nil
        }
        for token in refreshTokens.keys { refreshTokens[token]?.isDelivered = false }
        return app
    }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        try await send(request, from: app)
    }

    func send(_ request: HTTPRequest, from sender: Int) async throws(TransportError) -> HTTPResponse {
        guard sender == app else { throw .offline }
        let isOAuth = request.url.path.hasPrefix("/oauth/")
        let form = isOAuth ? (try? formFields(String(decoding: request.body ?? Data(), as: UTF8.self))) ?? [:] : [:]
        let kind = kind(of: request, form)
        let refreshed = kind == .refresh ? refreshTokens[form["refresh_token", default: ""]]?.grant : nil
        if kind == .refresh { startRefresh(refreshed) }
        defer { if let refreshed, sender == app { grants[refreshed].refreshIsInFlight = false } }
        let fault = faults.isEmpty ? nil : faults.removeFirst()

        try await travel(from: sender)
        if paused.contains(kind) {
            await withCheckedContinuation { held[kind, default: []].append($0) }
            try checkConnection(of: sender)
        }
        let answer: Answer
        switch fault {
        case .offline: throw .offline
        case .slowDown:
            if let refreshed { grants[refreshed].noRefreshBefore = clock.now + TimeInterval(retryAfter) }
            answer = Self.error(429, "slow_down", headers: ["Retry-After": "\(retryAfter)"])
        case .unavailable: answer = Self.error(503, "temporarily_unavailable")
        case .responseLost, nil:
            switch kind {
            case .refresh: answer = refresh(form)
            case .exchange: answer = exchange(form)
            case .revocation: answer = revoke(form)
            case .other: answer = bootstrap(request)
            }
        }
        try await travel(from: sender)
        if fault == .responseLost { throw .offline }
        if let token = answer.refreshToken { refreshTokens[token]?.isDelivered = true }
        return answer.response
    }

    private func kind(of request: HTTPRequest, _ form: [String: String]) -> Kind {
        guard request.url.path.hasPrefix("/oauth/") else { return .other }
        if form["client_id"] != "serviceradar-mobile" { violations.append("sent a wrong client_id") }
        switch (request.url.path, form["grant_type"]) {
        case ("/oauth/revoke", nil): return .revocation
        case ("/oauth/token", "refresh_token"): return .refresh
        case ("/oauth/token", "authorization_code"): return .exchange
        default:
            violations.append("sent an unknown OAuth request")
            return .other
        }
    }

    /// One way over the network. Gives other callers a chance to run, as a network would.
    private func travel(from sender: Int) async throws(TransportError) {
        if let start = tick {
            legs += 1
            let arrival = start + [1, 3, 2, 1, 4][legs % 5]
            while let tick, tick < arrival { await withCheckedContinuation { travelling.append($0) } }
        } else {
            for _ in 0..<3 { await Task.yield() }
        }
        try checkConnection(of: sender)
    }

    private func checkConnection(of sender: Int) throws(TransportError) {
        guard sender == app else { throw .offline }
        if Task.isCancelled { throw .cancelled }
    }

    private func startRefresh(_ grant: Int?) {
        refreshRequests += 1
        guard let grant else { return }
        if grants[grant].refreshIsInFlight { violations.append("two refreshes at once") }
        grants[grant].refreshIsInFlight = true
        if let earliest = grants[grant].noRefreshBefore, clock.now < earliest {
            violations.append("refreshed during the pause the server asked for")
        }
    }

    private func refresh(_ form: [String: String]) -> Answer {
        guard let presented = form["refresh_token"], let token = refreshTokens[presented] else {
            return invalidGrant(nil)
        }
        guard grants[token.grant].isOpen else { return invalidGrant(token.grant) }
        guard let spentAt = token.spentAt else {
            let pair = issueTokens(token.grant)
            refreshTokens[presented]?.spentAt = clock.now
            refreshTokens[presented]?.successor = pair.refreshToken
            return Self.answer(pair)
        }

        guard let successor = token.successor, let next = refreshTokens[successor] else {
            violations.append("used a refresh token replaced more than one step back")
            return invalidGrant(token.grant)
        }
        if next.isDelivered || store.hasSaved(successor) {
            violations.append("used a spent refresh token while holding its successor")
        }
        guard next.spentAt == nil, clock.now.timeIntervalSince(spentAt) <= 60 else { return invalidGrant(token.grant) }
        retriesAccepted += 1
        let pair = issueTokens(token.grant)
        refreshTokens[successor]?.spentAt = clock.now
        refreshTokens[presented]?.successor = pair.refreshToken
        return Self.answer(pair)
    }

    private func exchange(_ form: [String: String]) -> Answer {
        if grants.contains(where: \.refreshIsInFlight) { exchangesDuringARefresh += 1 }
        guard let grant = codes.removeValue(forKey: form["code", default: ""]) else { return invalidGrant(nil) }
        return Self.answer(issueTokens(grant))
    }

    private func revoke(_ form: [String: String]) -> Answer {
        if let token = refreshTokens[form["token", default: ""]] { grants[token.grant].isOpen = false }
        return Answer(response: HTTPResponse(status: 200))
    }

    private func bootstrap(_ request: HTTPRequest) -> Answer {
        apiRequests += 1
        let name = String(request.headers["Authorization", default: ""].dropFirst("Bearer ".count))
        if !store.hasSaved(name) { violations.append("used an access token before storing it") }
        guard let token = accessTokens[name], grants[token.grant].isOpen, clock.now < token.expiry else {
            return Self.error(401, "invalid_token")
        }
        let body = #"{"api_level":1,"user":{},"permissions":[],"features":[],"home_dashboard":null}"#
        return Answer(response: HTTPResponse(status: 200, body: Data(body.utf8)))
    }

    private func open(user: Int) -> Int {
        for grant in grants.indices where grants[grant].user == user { grants[grant].isOpen = false }
        grants.append(Grant(user: user))
        return grants.count - 1
    }

    private func issueTokens(_ grant: Int) -> TokenPair {
        issued += 1
        let expiry = clock.now + Self.accessLifetime
        accessTokens["access-\(issued)"] = (grant, expiry)
        refreshTokens["refresh-\(issued)"] = RefreshToken(grant: grant)
        return TokenPair(accessToken: "access-\(issued)", refreshToken: "refresh-\(issued)", expiresAt: expiry)
    }

    private func invalidGrant(_ grant: Int?) -> Answer {
        if let grant {
            grants[grant].isOpen = false
            endedGrants.insert(grant)
        }
        return Self.error(400, "invalid_grant")
    }

    private static func answer(_ pair: TokenPair) -> Answer {
        let body = """
            {"access_token":"\(pair.accessToken)","token_type":"Bearer","expires_in":\(Int(accessLifetime)),
             "refresh_token":"\(pair.refreshToken ?? "")","scope":"mobile"}
            """
        return Answer(response: HTTPResponse(status: 200, body: Data(body.utf8)), refreshToken: pair.refreshToken)
    }

    private static func error(_ status: Int, _ code: String, headers: [String: String] = [:]) -> Answer {
        Answer(response: HTTPResponse(status: status, headers: headers, body: Data(#"{"error":"\#(code)"}"#.utf8)))
    }
}
