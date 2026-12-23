import Foundation
import ServiceRadarCore

// The parts of the HTTP transport that do not need the operating system.

extension TransportError {
    public init(_ error: any Error) {
        if error is CancellationError {
            self = .cancelled
            return
        }
        switch (error as? URLError)?.code {
        case .cancelled?: self = .cancelled
        case .serverCertificateUntrusted?, .serverCertificateHasBadDate?, .serverCertificateNotYetValid?,
            .serverCertificateHasUnknownRoot?:
            self = .untrustedCertificate
        case .notConnectedToInternet?, .timedOut?, .cannotFindHost?, .dnsLookupFailed?, .cannotConnectToHost?,
            .networkConnectionLost?, .secureConnectionFailed?, .internationalRoamingOff?, .callIsActive?,
            .dataNotAllowed?:
            self = .offline
        default: self = (error as? TransportError) ?? .failed
        }
    }
}

extension AsyncSequence where Element == UInt8 {
    /// All bytes. Stops reading and throws once there are more than the limit.
    @inlinable public func collected(upTo limit: Int) async throws -> Data {
        var bytes: [UInt8] = []
        for try await byte in self {
            guard bytes.count < limit else { throw TransportError.failed }
            bytes.append(byte)
        }
        return Data(bytes)
    }
}
