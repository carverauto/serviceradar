import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards

/// Decides what the app shows. Views read the properties and call the methods.
///
/// No work starts and no request is sent while the app is locked: they wait, also with an answer of the browser.
@MainActor @Observable
public final class AppModel {
    private struct Connection {
        let installation: Installation
        let endpoints: OAuthEndpoints
        let session: Session
        let client: APIClient
    }

    public private(set) var state = AppState.starting {
        didSet {
            isRefreshing = false
            updateScreens()
        }
    }
    /// The screens of the installation that is `ready`.
    public private(set) var screens: Screens?
    public private(set) var list = InstallationList()
    /// Installations that are being signed out and deleted.
    public var removing: Set<UUID> { Set(removals.keys) }
    private var removals: [UUID: Task<Void, Never>] = [:]
    /// Still saved, because its tokens or data could not be deleted.
    public private(set) var notRemoved: Installation?
    /// What the user types on the connect screen.
    public var addressInput = "" {
        didSet {
            guard addressInput != oldValue else { return }
            addressProblem = nil
            // The failure is about the address from before.
            if case .failed(_, during: .check) = state { state = .connect }
        }
    }
    /// Why the entered text is not an address. Set when the user tries to connect.
    public private(set) var addressProblem: InstallationAddress.ParseError?

    public let lock: AppLock
    @ObservationIgnored private let storage: any InstallationStorage
    @ObservationIgnored private let transport: any HTTPTransport
    @ObservationIgnored private let browser: any SignInBrowser
    @ObservationIgnored private let digest: any SHA256Digest
    @ObservationIgnored private let deviceName: String
    @ObservationIgnored private let now: @Sendable () -> Date

    /// The work that decides the next screen. Cancelled when the user goes elsewhere.
    @ObservationIgnored private var work: Task<Void, Never>?
    /// The work asks the server again what the user may do. Ends with the next state.
    @ObservationIgnored private var isRefreshing = false
    /// Kept until the app stops: two sessions of one installation would use the same refresh token.
    @ObservationIgnored private var connections: [UUID: Connection] = [:]
    /// The last sign-in of each installation, whose tokens may still be on the way.
    @ObservationIgnored private var exchanges: [UUID: Task<Void, any Error>] = [:]

    public init(
        storage: any InstallationStorage, transport: any HTTPTransport, browser: any SignInBrowser,
        digest: any SHA256Digest, deviceName: String, lock: AppLock, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.storage = storage
        self.transport = LockedTransport(lock: lock, transport: transport)
        self.browser = browser
        self.digest = digest
        self.deviceName = deviceName
        self.lock = lock
        self.now = now
    }

    /// Opens the installation used last. Only the first call after launch does something.
    public func start() {
        guard state == .starting else { return }
        if lock.isOpen { return loadList() }
        work?.cancel()
        work = Task {
            await lock.opened()
            if !Task.isCancelled { loadList() }
        }
    }

    public func retry() {
        guard case .failed(_, let step) = state else { return }
        switch step {
        case .start: loadList()
        case .check(let address): check(address)
        case .open(let installation): open(installation)
        case .signOut(let installation): signOut(of: installation)
        }
    }

    /// Gives up a saved list that cannot be read, with the tokens and data of its installations.
    public func startOver() {
        guard case .failed(.savedListUnreadable, _) = state else { return }
        run(.starting) {
            do {
                try await self.storage.deleteMapTiles()
                guard !Task.isCancelled else { return self.state }
                try self.storage.deleteAll()
            } catch {
                return .failed(.storageUnavailable, during: .start)
            }
            self.lock.switchOff()
            self.list = InstallationList()
            self.addressInput = ""
            return .connect
        }
    }

    /// The app is no longer on the screen.
    public func leftScreen() { lock.left(isSigningIn: isBrowserOpen) }

    /// The page of a sign-in is over the app.
    @ObservationIgnored public private(set) var isBrowserOpen = false

    // MARK: Installations

    public func addInstallation() {
        if case .starting = state { return }
        showConnect()
    }

    /// Stops the check of an address, so the user can correct it. Without one, leaves the
    /// connect screen for the active installation.
    public func cancelAdding() {
        if case .checking = state { return show(.connect) }
        if let installation = state.installation,
            !list.installations.contains(where: { $0.id == installation.id })
        {
            addressInput = installation.name
            return show(.connect)
        }
        if list.active != nil { openActive() }
    }

    /// Checks the address the user entered, or opens its installation when it is already saved.
    public func connect() {
        do { check(try InstallationAddress(addressInput)) } catch { addressProblem = error }
    }

    /// Makes an installation the active one and shows it.
    public func open(_ installation: Installation) {
        guard !removing.contains(installation.id) else { return }
        var changed = list
        guard let selected = changed.select(installation.id, at: now()) else {
            // A retry or a return to an exchange in progress can precede the first save.
            if let pending = connections[installation.id]?.installation {
                run(.loading(pending)) { await self.load(pending) }
            }
            return
        }
        guard save(changed) else { return show(.failed(.storageUnavailable, during: .open(installation))) }
        run(.loading(selected)) { await self.load(selected) }
    }

    /// Signs out of an installation and deletes it from this device.
    public func remove(_ installation: Installation) {
        let id = installation.id
        guard list.installations.contains(where: { $0.id == id }), removals[id] == nil else { return }
        notRemoved = nil
        if let shown = state.installation, shown.id == id { show(.signingOut(shown)) }
        // Not the current work: it goes on when the user opens another installation.
        removals[id] = Task {
            let isEnded = await endSession(of: installation)
            var changed = list
            changed.remove(id)
            if isEnded, save(changed) {
                connections[id] = nil
                exchanges[id] = nil
                if changed.installations.isEmpty { lock.switchOff() }
            } else {
                notRemoved = installation
            }
            removals[id] = nil
            if case .signingOut(let shown) = state, shown.id == id { openActive() }
        }
    }

    public func dismissNotRemoved() { notRemoved = nil }

    // MARK: Session

    public func signIn() {
        guard case .signIn(let installation, _) = state else { return }
        run(.signingIn(installation)) { await self.signIn(to: installation) }
    }

    public func signOut() {
        if case .ready(let installation, _) = state { signOut(of: installation) }
    }

    private func signOut(of installation: Installation) {
        guard !removing.contains(installation.id) else { return }
        let ending = Task {
            await lock.opened()
            return await endSession(of: installation)
        }
        run(.signingOut(installation)) {
            await ending.value
                ? .signIn(installation, nil)
                : .failed(.storageUnavailable, during: .signOut(installation))
        }
    }

    /// Asks again what the user may do. Called when the app comes back to the front, and when
    /// a request of any screen ends with `APIError.sessionEnded`.
    public func refresh() {
        guard case .ready(let installation, let known) = state, let connection = connections[installation.id],
            !isRefreshing
        else { return }
        run(state) {
            do throws(APIError) {
                return .ready(installation, try await connection.client.bootstrap())
            } catch {
                switch error {
                case .sessionEnded: return await self.sessionEnded(installation)
                case .incompatible, .forbidden: return .failed(AppFailure(error), during: .open(installation))
                // The user goes on with what is known.
                default: return .ready(installation, known)
                }
            }
        }
        isRefreshing = true
    }

    /// Does nothing when the installation is no longer shown.
    private func refresh(_ id: UUID) {
        if state.installation?.id == id { refresh() }
    }

    // MARK: Steps

    /// Shows a state now and another one when the work is done, unless the user went elsewhere meanwhile.
    private func run(_ next: AppState, _ steps: @escaping @MainActor () async -> AppState) {
        show(next)
        work = Task {
            await lock.opened()
            guard !Task.isCancelled else { return }
            let result = await steps()
            if !Task.isCancelled { state = result }
        }
    }

    private func show(_ next: AppState) {
        work?.cancel()
        state = next
    }

    /// Nothing of one installation's screens stays when the user leaves it.
    private func updateScreens() {
        guard case .ready(let installation, let bootstrap) = state, let connection = connections[installation.id]
        else {
            screens?.close()
            screens = nil
            return
        }
        let home = Home(bootstrap)
        if let screens { return screens.show(home) }
        let id = installation.id
        let onSessionEnded: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.refresh(id) }
        }
        screens = Screens(
            api: DashboardsAPI(client: connection.client, onSessionEnded: onSessionEnded), home: home)
    }

    private func showConnect() {
        addressInput = ""
        show(.connect)
    }

    private func openActive() {
        guard let active = list.active else { return showConnect() }
        // The end of its removal shows the next screen.
        if removing.contains(active.id) { show(.signingOut(active)) } else { open(active) }
    }

    private func loadList() {
        do {
            if let document = try storage.loadList() {
                list = try InstallationList(document: document)
            } else {
                // The system keeps the tokens of a deleted app, and nothing can use them any more.
                try? storage.deleteAll()
            }
            openActive()
        } catch {
            let isUnreadable = error is InstallationList.Unreadable
            show(.failed(isUnreadable ? .savedListUnreadable : .storageUnavailable, during: .start))
        }
    }

    private func save(_ changed: InstallationList) -> Bool {
        guard let document = try? changed.document(), (try? storage.saveList(document)) != nil else { return false }
        list = changed
        return true
    }

    private func check(_ address: InstallationAddress) {
        if let saved = list.installation(at: address), !removing.contains(saved.id) { return open(saved) }
        run(.checking(address)) {
            do {
                let endpoints = try await self.discover(address)
                // A sign-in can save this address during discovery, and its removal may already have started.
                if let saved = self.list.installation(at: address) { await self.removals[saved.id]?.value }
                guard !Task.isCancelled else { return self.state }
                if let known = self.list.installation(at: address) {
                    // Keep the identity saved during discovery or retained after a failed removal.
                    self.open(known)
                    return self.state
                }
                let installation =
                    self.connections.values.first { $0.installation.address == address }?.installation
                    ?? Installation(id: UUID(), address: address, lastUsed: self.now())
                self.connect(installation, endpoints)
                return await self.load(installation)
            } catch {
                return .failed(AppFailure(error), during: .check(address))
            }
        }
    }

    private func load(_ installation: Installation) async -> AppState {
        // Its removal ends this work only when the screen is about it.
        state = .loading(installation)
        do {
            let connection = try await connection(to: installation)
            // The user may have left during the sign-in and come back before it was done.
            _ = await exchanges[installation.id]?.result
            guard try await connection.session.isSignedIn() else {
                // A provisional installation has no data; tile deletion affects other installations.
                if list.installation(at: installation.address) != nil {
                    try await deleteLeftovers(of: installation)
                }
                return .signIn(installation, nil)
            }
            let saved = try remember(installation)
            return .ready(saved, try await connection.client.bootstrap())
        } catch APIError.sessionEnded {
            return await sessionEnded(installation)
        } catch {
            return .failed(AppFailure(error), during: .open(installation))
        }
    }

    /// The one-time code may finish after the user has returned to another installation.
    private func remember(_ installation: Installation) throws -> Installation {
        if let saved = list.installation(at: installation.address) { return saved }
        // The user may have discovered this address long before signing in.
        let activate = state.installation?.id == installation.id
        var published = installation
        published.lastUsed = now()
        var changed = list
        changed.add(published, activate: activate)
        guard save(changed) else { throw AppFailure.storageUnavailable }
        return published
    }

    private func signIn(to installation: Installation) async -> AppState {
        do {
            let connection = try await connection(to: installation)
            let attempt = SignInAttempt(
                endpoints: connection.endpoints, installationID: installation.id, deviceName: deviceName,
                digest: digest)
            let answer: String?
            isBrowserOpen = true
            do { answer = try await browser.open(attempt.authorizationURL) } catch {
                isBrowserOpen = false
                return .signIn(installation, .noBrowser)
            }
            isBrowserOpen = false
            await lock.opened()
            guard let answer else { return .signIn(installation, nil) }
            let code = try attempt.authorizationCode(from: answer)
            guard !Task.isCancelled else { return state }
            // A task of its own: the server accepts the code once, so the tokens are kept even
            // when the user goes elsewhere before they arrive.
            let exchange = Task {
                try await connection.session.signIn(with: code)
                _ = try remember(installation)
            }
            exchanges[installation.id] = exchange
            try await exchange.value
            guard !Task.isCancelled else { return state }
            return await load(installation)
        } catch SignInError.refused(error: "access_denied", description: _) {
            // The user said no on the page, which is one more way to cancel.
            return .signIn(installation, nil)
        } catch is SignInError {
            return .signIn(installation, .notAccepted)
        } catch APIError.sessionEnded {
            return .signIn(installation, .notAccepted)
        } catch {
            return .failed(AppFailure(error), during: .open(installation))
        }
    }

    private func sessionEnded(_ installation: Installation) async -> AppState {
        do {
            try await deleteLeftovers(of: installation)
            return .signIn(installation, .sessionEnded)
        } catch {
            return .failed(.storageUnavailable, during: .signOut(installation))
        }
    }

    /// Without a session nothing of it may stay. The device may have refused to delete it before.
    private func deleteLeftovers(of installation: Installation) async throws {
        // Work the user left may learn this late, when the user has signed in again.
        guard !Task.isCancelled else { return }
        let tokens = Result { try storage.tokens(for: installation.id).clear() }
        let data = Result { try storage.deleteData(for: installation.id) }
        try await storage.deleteMapTiles()
        try tokens.get()
        try data.get()
    }

    /// Ends the session on the server when that can be reached, and deletes the tokens and
    /// data either way. Returns whether they are gone.
    private func endSession(of installation: Installation) async -> Bool {
        let isDataDeleted = (try? storage.deleteData(for: installation.id)) != nil
        let areTilesDeleted = (try? await storage.deleteMapTiles()) != nil
        let tokens = storage.tokens(for: installation.id)
        do {
            // Without tokens there is no session to end, and no need to wait for an answer. Tokens
            // that cannot be read are deleted all the same, and their session runs out by itself.
            if connections[installation.id] == nil, (try? tokens.load()) != nil {
                _ = try? await connection(to: installation)
            }
            if let known = connections[installation.id] {
                try await known.session.signOut()
            } else {
                try tokens.clear()
            }
            return isDataDeleted && areTilesDeleted
        } catch {
            return false
        }
    }

    // MARK: Connections

    private func connection(to installation: Installation) async throws -> Connection {
        if let known = connections[installation.id] { return known }
        return connect(installation, try await discover(installation.address))
    }

    private func discover(_ address: InstallationAddress) async throws -> OAuthEndpoints {
        switch try await Discovery.fetch(from: address, using: transport).signIn {
        case .available(let endpoints): return endpoints
        case .unavailable(let reason): throw AppFailure.signInUnavailable(reason)
        }
    }

    @discardableResult
    private func connect(_ installation: Installation, _ endpoints: OAuthEndpoints) -> Connection {
        // Two callers may have asked at the same time.
        if let known = connections[installation.id] { return known }
        let session = Session(
            endpoints: endpoints, transport: transport, store: storage.tokens(for: installation.id), now: now)
        let connection = Connection(
            installation: installation, endpoints: endpoints, session: session,
            client: APIClient(address: installation.address, transport: transport, session: session))
        connections[installation.id] = connection
        return connection
    }
}
