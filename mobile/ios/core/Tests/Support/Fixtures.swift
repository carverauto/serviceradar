import Foundation
import ServiceRadarCore
import Synchronization
import Testing

let host01 = try! InstallationAddress("host01.example.com")

func discoveryDocument(
    product: String = "serviceradar", apiLevel: Int = 1, signIn: String = #"{"available":true,"reason":null}"#,
    redirect: String = "com.serviceradar.mobile:/oauth/callback",
    authorizationPath: String = "/oauth/authorize", tokenPath: String = "/oauth/token"
) -> Data {
    Data(
        """
        {"product":"\(product)","api_level":\(apiLevel),"added_later":{"x":[1]},"sign_in":\(signIn),
         "oauth":{"client_id":"serviceradar-mobile","scope":"mobile","redirect_uri":"\(redirect)",
         "authorization_path":"\(authorizationPath)","token_path":"\(tokenPath)","revocation_path":"/oauth/revoke"}}
        """.utf8)
}

func oauthEndpoints() throws -> OAuthEndpoints {
    let discovery = try Discovery(document: discoveryDocument(), address: host01)
    guard case .available(let endpoints) = discovery.signIn else {
        throw DiscoveryError.notServiceRadar
    }
    return endpoints
}

/// A client whose session is signed in and needs no refresh.
func signedInClient(_ transport: some HTTPTransport, store: MemoryStore = MemoryStore()) throws -> APIClient {
    let clock = TestClock()
    try store.save(TokenPair(accessToken: "access-1", refreshToken: "refresh-1", expiresAt: clock.now + 3600))
    let session = Session(endpoints: try oauthEndpoints(), transport: transport, store: store, now: { clock.now })
    return APIClient(address: host01, transport: transport, session: session)
}

func formFields(_ text: String) throws -> [String: String] {
    let parts = try #require(URLComponents(string: "?" + text)?.queryItems)
    return Dictionary(parts.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first + " (repeated)" })
}

/// 32 zero bytes, the state of an attempt whose generator has run out.
let zeroState = String(repeating: "A", count: 43)

/// A code as a finished trip through the browser leaves it.
func authorizationCode(_ code: String) throws -> AuthorizationCode {
    var generator = ListedBytes()
    let attempt = SignInAttempt(
        endpoints: try oauthEndpoints(), installationID: UUID(), deviceName: "Test phone", digest: TestSHA256(),
        using: &generator)
    return try attempt.authorizationCode(from: "\(OAuthEndpoints.redirectURI)?code=\(code)&state=\(zeroState)")
}

/// Gives the listed bytes, then zeros.
struct ListedBytes: RandomNumberGenerator {
    var bytes: [UInt8] = []

    mutating func next() -> UInt64 { bytes.isEmpty ? 0 : UInt64(bytes.removeFirst()) }
}

final class TestClock: Sendable {
    private let time = Mutex(Date(timeIntervalSince1970: 1_800_000_000))

    var now: Date { time.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { time.withLock { $0 += seconds } }
}

final class MemoryStore: TokenStore {
    struct Unavailable: Error {}
    private struct State {
        var tokens: TokenPair?
        var everSaved: Set<String> = []
        var isAvailable = true
    }
    private let state = Mutex(State())

    var tokens: TokenPair? { state.withLock { $0.tokens } }
    func setAvailable(_ available: Bool) { state.withLock { $0.isAvailable = available } }
    var isAvailable: Bool { state.withLock { $0.isAvailable } }
    func hasSaved(_ token: String) -> Bool { state.withLock { $0.everSaved.contains(token) } }

    func load() throws -> TokenPair? { try change { $0.tokens } }

    func save(_ tokens: TokenPair) throws {
        try change {
            $0.tokens = tokens
            $0.everSaved.formUnion([tokens.accessToken, tokens.refreshToken ?? tokens.accessToken])
        }
    }

    func clear() throws { try change { $0.tokens = nil } }

    private func change<Value: Sendable>(_ body: (inout State) -> Value) throws -> Value {
        try state.withLock {
            guard $0.isAvailable else { throw Unavailable() }
            return body(&$0)
        }
    }
}

/// Answers every request the same way and records what was sent.
actor StubTransport: HTTPTransport {
    private(set) var requests: [HTTPRequest] = []
    private let answer: Result<HTTPResponse, TransportError>

    init(_ status: Int, headers: [String: String] = [:], body: Data = Data()) {
        answer = .success(HTTPResponse(status: status, headers: headers, body: body))
    }

    init(failing error: TransportError) { answer = .failure(error) }

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        requests.append(request)
        return try answer.get()
    }
}
