import Foundation
import ServiceRadarCore

private let address = try! InstallationAddress("host01.example.com:8443")

/// No document can point the app at another host, whether the input is the whole
/// document or a path inside a valid one.
@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzDiscovery(_ data: UnsafePointer<UInt8>?, _ size: Int) -> CInt {
    let input = UnsafeBufferPointer(start: data, count: size)
    checkOrigin(of: Data(input))

    let path = String(decoding: input, as: UTF8.self)
    for field in ["authorization_path", "token_path", "revocation_path"] {
        var oauth = [
            "client_id": "serviceradar-mobile", "scope": "mobile",
            "redirect_uri": "com.serviceradar.mobile:/oauth/callback",
            "authorization_path": "/a", "token_path": "/t", "revocation_path": "/r",
        ]
        oauth[field] = path
        let document: [String: Any] = [
            "product": "serviceradar", "api_level": 1, "sign_in": ["available": true], "oauth": oauth,
        ]
        checkOrigin(of: try! JSONSerialization.data(withJSONObject: document))
    }
    return 0
}

private func checkOrigin(of document: Data) {
    guard let discovery = try? Discovery(document: document, address: address),
        case .available(let endpoints) = discovery.signIn
    else { return }
    for url in [endpoints.authorizationURL, endpoints.tokenURL, endpoints.revocationURL] {
        precondition(url.absoluteString.utf8.starts(with: "https://host01.example.com:8443/".utf8))
    }
}
