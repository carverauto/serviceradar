import Foundation

/// The signed-in state of one installation. The only owner of its tokens.
///
/// Refresh tokens are single use. The server accepts the previous one again for 60
/// seconds, and only until its successor is used, so there is one refresh at a time
/// and a new pair is stored before any part of it is used. Only the server ends a
/// session; being offline or refused for a while never does.
public actor Session {
    /// Refresh this long before expiry, so a request does not leave with a token that
    /// runs out on the way.
    static let refreshMargin: TimeInterval = 60

    private let oauth: OAuthClient
    private let store: any TokenStore
    private let now: @Sendable () -> Date

    private var loaded = false
    /// The pair in use. Always the same as the stored one.
    private var tokens: TokenPair?
    /// A pair the server issued but the device has not stored yet.
    private var unsaved: TokenPair?
    private var refreshTask: Task<Result<TokenPair, APIError>, Never>?
    /// The time in which the server asked for no further refresh. Has a start, so a clock
    /// that is moved back does not make it longer.
    private var pause: Range<Date>?
    /// Goes up when the user signs in or out. The last of two that overlap wins.
    private var generation = 0
    /// Goes up when a sign-in is done. A request from before must not go on in the new session,
    /// which can be another user's.
    private var signIns = 0

    /// An access token and the sign-in it is from.
    struct AccessToken {
        let value: String
        fileprivate let signIn: Int
    }

    public init(
        endpoints: OAuthEndpoints, transport: any HTTPTransport, store: any TokenStore,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        oauth = OAuthClient(endpoints: endpoints, transport: transport, now: now)
        self.store = store
        self.now = now
    }

    public func isSignedIn() throws(APIError) -> Bool {
        try storedTokens() != nil
    }

    /// Trades the code for tokens. `sessionEnded` means the server refused the code,
    /// and the user has to start again.
    public func signIn(with code: AuthorizationCode) async throws(APIError) {
        generation += 1
        let started = generation
        // Until the answer is here, the session from before keeps working.
        let pair = try await oauth.exchange(code)
        guard started == generation else {
            await revoke(pair)
            throw .sessionEnded
        }
        drop()
        loaded = true
        signIns += 1
        try adopt(pair)
    }

    /// Clears the tokens on this device, then revokes them when the server can be reached.
    ///
    /// Throws only when the device could not clear its storage. Calling it again retries.
    public func signOut() async throws(APIError) {
        generation += 1
        let last = unsaved ?? (try? storedTokens())
        let cleared = forget()
        if let last { await revoke(last) }
        if !cleared { throw .storageUnavailable }
    }

    /// An access token to send now. Pass the token a 401 answered to get a different one of the
    /// same session.
    func accessToken(replacing rejected: AccessToken? = nil) async throws(APIError) -> AccessToken {
        let signIn = signIns
        if let rejected, rejected.signIn != signIn { throw .sessionEnded }
        return AccessToken(value: try await usableToken(replacing: rejected?.value), signIn: signIn)
    }

    private func usableToken(replacing rejected: String?) async throws(APIError) -> String {
        let tokens = try currentTokens()
        let isAccepted = tokens.accessToken != rejected
        // Without a refresh token only the server can say that the session is over.
        if isAccepted, tokens.refreshToken == nil || now() < tokens.expiresAt - Self.refreshMargin {
            return tokens.accessToken
        }
        do {
            return try await refresh(tokens).accessToken
        } catch {
            // The clock is read here, because the refresh can take longer than the token had left.
            if isAccepted, error != .sessionEnded, now() < tokens.expiresAt { return tokens.accessToken }
            throw error
        }
    }

    private func currentTokens() throws(APIError) -> TokenPair {
        guard let tokens = try storedTokens() else { throw .sessionEnded }
        return tokens
    }

    private func storedTokens() throws(APIError) -> TokenPair? {
        if let unsaved {
            // The pair before this one can still have a working access token.
            do { try adopt(unsaved) } catch { if tokens == nil { throw error } }
        }
        if !loaded {
            do { tokens = try store.load() } catch { throw .storageUnavailable }
            loaded = true
        }
        return tokens
    }

    private func refresh(_ tokens: TokenPair) async throws(APIError) -> TokenPair {
        guard unsaved == nil else { throw .storageUnavailable }
        guard let refreshToken = tokens.refreshToken else {
            forget()
            throw .sessionEnded
        }
        let time = now()
        if let pause, pause.contains(time) {
            throw .serverUnavailable(retryAfter: pause.upperBound.timeIntervalSince(time))
        }
        // A task of its own, so a caller that is cancelled does not stop it for the others.
        let task = refreshTask ?? Task { await runRefresh(of: tokens, using: refreshToken) }
        refreshTask = task
        return try await task.value.get()
    }

    private func runRefresh(of old: TokenPair, using refreshToken: String) async -> Result<TokenPair, APIError> {
        let answer: Result<TokenPair, APIError>
        do { answer = .success(try await oauth.refresh(refreshToken)) } catch { answer = .failure(error) }
        do throws(APIError) {
            // The user signed in or out meanwhile. The answer is for the old session.
            guard tokens == old else { return .failure(.sessionEnded) }
            refreshTask = nil
            switch answer {
            case .success(let pair):
                try adopt(pair)
            case .failure(.sessionEnded):
                forget()
            case .failure(.serverUnavailable(let seconds?)):
                let start = now()
                pause = start..<(start + seconds)
            case .failure:
                break
            }
            return answer
        } catch {
            return .failure(error)
        }
    }

    /// Also in a task of its own: closing the screen must not leave the session open on the server.
    private func revoke(_ pair: TokenPair) async {
        await Task { await oauth.revoke(pair.refreshToken ?? pair.accessToken) }.value
    }

    /// Stores a pair, then puts it to use. A pair that cannot be stored is kept and
    /// tried again on the next call.
    private func adopt(_ pair: TokenPair) throws(APIError) {
        unsaved = pair
        do { try store.save(pair) } catch { throw .storageUnavailable }
        tokens = pair
        unsaved = nil
    }

    /// Returns whether the stored tokens are gone too.
    @discardableResult
    private func forget() -> Bool {
        drop()
        return (try? store.clear()) != nil
    }

    private func drop() {
        refreshTask = nil
        pause = nil
        tokens = nil
        unsaved = nil
    }
}
