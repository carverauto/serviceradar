import Foundation
import ServiceRadarCore
import Testing

@Suite struct DiscoveryTests {
    @Test func resolvesEndpointsOnTheInstallation() throws {
        let address = try InstallationAddress("host01.example.com:8443")
        let discovery = try Discovery(document: discoveryDocument(), address: address)
        guard case .available(let endpoints) = discovery.signIn else {
            Issue.record("sign-in should be available")
            return
        }
        #expect(endpoints.authorizationURL.absoluteString == "https://host01.example.com:8443/oauth/authorize")
        #expect(endpoints.tokenURL.absoluteString == "https://host01.example.com:8443/oauth/token")
        #expect(endpoints.revocationURL.absoluteString == "https://host01.example.com:8443/oauth/revoke")
    }

    @Test(arguments: [
        (Data("<html></html>".utf8), DiscoveryError.notServiceRadar),
        (discoveryDocument(product: "other"), .notServiceRadar),
        (discoveryDocument(apiLevel: 2), .incompatible(.appTooOld)),
        (discoveryDocument(apiLevel: 0), .incompatible(.serverTooOld)),
        // The rest of the document may look different at a level this app does not know.
        (Data(#"{"product":"serviceradar","api_level":2}"#.utf8), .incompatible(.appTooOld)),
        (Data(#"{"product":"serviceradar","api_level":1}"#.utf8), .notServiceRadar),
        (discoveryDocument(redirect: "https://host02.example.com/callback"), .notServiceRadar),
        // Checked the same way when sign-in is not available.
        (
            discoveryDocument(
                signIn: #"{"available":false,"reason":"passive_proxy"}"#,
                redirect: "https://host02.example.com/callback"),
            .notServiceRadar
        ),
        (
            Data(#"{"product":"serviceradar","api_level":1,"sign_in":{"available":false,"reason":null}}"#.utf8),
            .notServiceRadar
        ),
    ])
    func refuses(document: Data, error: DiscoveryError) {
        #expect(throws: error) { try Discovery(document: document, address: host01) }
    }

    @Test(arguments: [
        "", "oauth/token", "//host02.example.com/token", ".example.net/token", "@host02.example.com/token",
        "https://host02.example.com/token", "/oauth/token?next=1", "/oauth/token#x", "/oauth token",
        "/oauth/%2e%2e/token",
    ])
    func refusesPathsThatAreNotPlain(path: String) {
        #expect(throws: DiscoveryError.notServiceRadar) {
            try Discovery(document: discoveryDocument(tokenPath: path), address: host01)
        }
    }

    @Test(arguments: [
        (#"{"available":false,"reason":"passive_proxy"}"#, Discovery.UnavailableReason.passiveProxy),
        (#"{"available":false,"reason":"added_later"}"#, .other),
        (#"{"available":false}"#, .other),
    ])
    func saysWhySignInIsUnavailable(signIn: String, reason: Discovery.UnavailableReason) throws {
        let discovery = try Discovery(document: discoveryDocument(signIn: signIn), address: host01)
        #expect(discovery.signIn == .unavailable(reason))
    }

    @Test func fetchesTheDocumentWithoutCredentials() async throws {
        let transport = StubTransport(200, body: discoveryDocument())
        let discovery = try await Discovery.fetch(from: host01, using: transport)
        #expect(discovery == (try Discovery(document: discoveryDocument(), address: host01)))
        let request = try #require(await transport.requests.first)
        #expect(request.url.absoluteString == "https://host01.example.com/.well-known/serviceradar/mobile")
        #expect(request.headers["Authorization"] == nil)
    }

    @Test(arguments: [
        (StubTransport(failing: .offline), DiscoveryError.unreachable(.offline)),
        (StubTransport(503, headers: ["retry-after": "30"]), .unreachable(.serverUnavailable(retryAfter: 30))),
        (StubTransport(500), .unreachable(.serverUnavailable(retryAfter: nil))),
        (StubTransport(failing: .cancelled), .unreachable(.cancelled)),
        (StubTransport(failing: .untrustedCertificate), .unreachable(.untrustedCertificate)),
        (StubTransport(404), .notServiceRadar),
        (StubTransport(302, headers: ["Location": "https://host02.example.com/"]), .notServiceRadar),
        // A valid document that is longer than any real one.
        (
            StubTransport(200, body: discoveryDocument() + Data(repeating: UInt8(ascii: " "), count: 1024 * 1024)),
            .notServiceRadar
        ),
    ])
    func explainsAFailedFetch(transport: StubTransport, error: DiscoveryError) async {
        await #expect(throws: error) { try await Discovery.fetch(from: host01, using: transport) }
        #expect(await transport.requests.count == 1)
    }
}
