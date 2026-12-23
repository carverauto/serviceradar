import Foundation
import ServiceRadarCore

private struct Repeating: RandomNumberGenerator {
    let value: UInt64
    func next() -> UInt64 { value }
}

private struct NoDigest: SHA256Digest {
    func sha256(_ data: Data) -> Data { data }
}

private func attempt(_ value: UInt64) -> SignInAttempt {
    let document = """
        {"product":"serviceradar","api_level":1,"sign_in":{"available":true},"oauth":{
        "client_id":"serviceradar-mobile","scope":"mobile",
        "redirect_uri":"com.serviceradar.mobile:/oauth/callback",
        "authorization_path":"/a","token_path":"/t","revocation_path":"/r"}}
        """
    let address = try! InstallationAddress("host01.example.com")
    guard case .available(let endpoints) = try! Discovery(document: Data(document.utf8), address: address).signIn
    else { fatalError("sign-in is available in this document") }
    var generator = Repeating(value: value)
    return SignInAttempt(
        endpoints: endpoints, installationID: UUID(), deviceName: "Fuzz", digest: NoDigest(), using: &generator)
}

// The state of the first attempt is 43 times "A", as in the seed input.
private let mine = attempt(0)
private let other = attempt(1)

/// A callback is accepted by at most one attempt, and only at the app's own address.
@_cdecl("LLVMFuzzerTestOneInput")
public func fuzzSignInCallback(_ data: UnsafePointer<UInt8>?, _ size: Int) -> CInt {
    let callback = String(decoding: UnsafeBufferPointer(start: data, count: size), as: UTF8.self)
    guard (try? mine.authorizationCode(from: callback)) != nil else { return 0 }
    precondition(callback.utf8.starts(with: "com.serviceradar.mobile:/oauth/callback?".utf8))
    precondition((try? other.authorizationCode(from: callback)) == nil)
    return 0
}
