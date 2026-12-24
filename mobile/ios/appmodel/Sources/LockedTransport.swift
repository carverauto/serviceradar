import ServiceRadarCore

/// Sends nothing while the app is locked or off the screen.
///
/// A request that only reads ends when the app leaves the screen, and is sent again when the lock is open. Any other
/// goes on: it is what the user has confirmed, or its answer holds new tokens, and a lost one signs the user out.
struct LockedTransport: HTTPTransport {
    let lock: AppLock
    let backgroundTime: any BackgroundTime
    let transport: any HTTPTransport

    func send(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        guard request.isRead else { return try await finish(request) }
        do {
            return try await lock.reading { [transport] in try await transport.send(request) }
        } catch {
            throw error as? TransportError ?? .cancelled
        }
    }

    /// Without time in the background, the system could stop the app before the request is sent, and it would go out
    /// when the user comes back to the locked app. Or the answer would find nobody.
    private func finish(_ request: HTTPRequest) async throws(TransportError) -> HTTPResponse {
        await lock.opened()
        if Task.isCancelled { throw .cancelled }
        let end = await backgroundTime.begin()
        let answer: Result<HTTPResponse, TransportError>
        do throws(TransportError) {
            answer = .success(try await transport.send(request))
        } catch {
            answer = .failure(error)
        }
        await end()
        return try answer.get()
    }
}
