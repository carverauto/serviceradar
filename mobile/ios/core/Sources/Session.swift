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
    /// Goes up when the session changes hands. A refresh from before is then ignored.
    private var generation = 0

    public init(
        endpoints: OAuthEndpoints, transport: any HTTPTransport, store: any TokenStore,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        oauth = OAuthClient(endpoints: endpoints, transport: transport, now: now)
        self.store = store
        self.now = now
    }

    public func isSignedIn() throws(APIError) -> Bool {
        try current() != nil
    }

    /// Trades the code for tokens. `sessionEnded` means the server refused the code,
    /// and the user has to start again.
    public func signIn(with code: AuthorizationCode) async throws(APIError) {
        generation += 1
        refreshTask = nil
        let started = generation
        let pair = try await oauth.exchange(code)
        guard started == generation else {
            await oauth.revoke(pair.refreshToken ?? pair.accessToken)
            throw .sessionEnded
        }
        loaded = true
        tokens = nil
        try adopt(pair)
    }

    /// Clears the tokens on this device, then revokes them when the server can be reached.
    ///
    /// Throws only when the device could not clear its storage. Calling it again retries.
    public func signOut() async throws(APIError) {
        let last = unsaved ?? (try? current())
        let cleared = forget()
        if let last { await oauth.revoke(last.refreshToken ?? last.accessToken) }
        if !cleared { throw .storageUnavailable }
    }

    /// An access token to send now. Pass the token a 401 answered to get a different one.
    func accessToken(replacing rejected: String? = nil) async throws(APIError) -> String {
        guard let tokens = try current() else { throw .sessionEnded }
        let usable = tokens.accessToken != rejected && now() < tokens.expiresAt
        let fresh = now() < tokens.expiresAt - Self.refreshMargin
        if usable, fresh || tokens.refreshToken == nil { return tokens.accessToken }
        do {
            return try await refresh(tokens).accessToken
        } catch {
            if usable, error != .sessionEnded { return tokens.accessToken }
            throw error
        }
    }

    private func current() throws(APIError) -> TokenPair? {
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
        // A task of its own, so a caller that is cancelled does not stop it for the others.
        let task = refreshTask ?? Task { [generation] in await runRefresh(refreshToken, started: generation) }
        refreshTask = task
        return try await task.value.get()
    }

    private func runRefresh(_ refreshToken: String, started: Int) async -> Result<TokenPair, APIError> {
        do throws(APIError) {
            let pair = try await oauth.refresh(refreshToken)
            guard started == generation else { return .failure(.sessionEnded) }
            refreshTask = nil
            try adopt(pair)
            return .success(pair)
        } catch {
            guard started == generation else { return .failure(.sessionEnded) }
            refreshTask = nil
            if error == .sessionEnded { forget() }
            return .failure(error)
        }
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
        generation += 1
        refreshTask = nil
        tokens = nil
        unsaved = nil
        loaded = true
        return (try? store.clear()) != nil
    }
}
