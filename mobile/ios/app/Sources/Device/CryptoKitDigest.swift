import CryptoKit
import Foundation
import ServiceRadarCore

struct CryptoKitDigest: ServiceRadarCore.SHA256Digest {
    func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
}
