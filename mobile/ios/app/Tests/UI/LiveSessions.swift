/// What the server knows about the live views of the app.
extension Phone {
    /// Until the app watches in its session of this number, and has opened no later one.
    func waitForLiveSession(_ number: Int) {
        waitUntil("live session \(number)") {
            guard let sessions = try? StubServer.liveSessions() else { return false }
            return sessions.count == number && sessions.last?.isWatched == true
        }
    }

    func waitForNoLiveSession(_ when: String) {
        waitUntil("no live session \(when)") {
            (try? StubServer.liveSessions())?.allSatisfy(\.isClosed) == true
        }
    }
}
