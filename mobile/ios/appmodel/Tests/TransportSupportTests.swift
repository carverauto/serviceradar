import Foundation
import ServiceRadarAppModel
import ServiceRadarCore
import Synchronization
import Testing

@Suite struct TransportSupportTests {
    @Test(arguments: [
        (URLError.Code.serverCertificateUntrusted, TransportError.untrustedCertificate),
        (.serverCertificateHasUnknownRoot, .untrustedCertificate),
        (.serverCertificateHasBadDate, .untrustedCertificate),
        (.notConnectedToInternet, .offline),
        (.timedOut, .offline),
        (.networkConnectionLost, .offline),
        (.cancelled, .cancelled),
        (.badServerResponse, .failed),
    ])
    func namesTheReasonOfTheSystem(code: URLError.Code, error: TransportError) {
        #expect(TransportError(URLError(code)) == error)
    }

    @Test func aCancelledTaskIsNotAFailure() {
        #expect(TransportError(CancellationError()) == .cancelled)
    }

    @Test func readsNoMoreThanOneByteOverTheLimit() async throws {
        #expect(try await Bytes(count: 4).collected(upTo: 4) == Data([0, 1, 2, 3]))
        let endless = Bytes(count: .max)
        await #expect(throws: TransportError.failed) { try await endless.collected(upTo: 4) }
        #expect(endless.read.withLock { $0 } == 5)
    }
}

private final class Bytes: AsyncSequence, AsyncIteratorProtocol, Sendable {
    let read = Mutex(0)
    private let count: Int

    init(count: Int) { self.count = count }

    func makeAsyncIterator() -> Bytes { self }
    func next() async throws -> UInt8? {
        read.withLock {
            guard $0 < count else { return nil }
            defer { $0 += 1 }
            return UInt8($0)
        }
    }
}
