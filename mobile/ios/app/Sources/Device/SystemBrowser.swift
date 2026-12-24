import AuthenticationServices
import ServiceRadarAppModel
import UIKit

/// Opens the sign-in page in the system's browser session, which knows the user's web login.
@MainActor final class SystemBrowser: SignInBrowser {
    private struct CannotOpen: Error {}

    /// The system does not keep it for the session.
    private var anchor: Anchor?

    func open(_ url: URL) async throws -> String? {
        let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
        guard let window = windows.first else { throw CannotOpen() }
        let anchor = Anchor(window: window)
        self.anchor = anchor
        defer { self.anchor = nil }

        let (answers, answer) = AsyncThrowingStream<String, any Error>.makeStream()
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme("com.serviceradar.mobile")) {
            @Sendable callback, error in
            if let callback { answer.yield(callback.absoluteString) }
            answer.finish(throwing: callback == nil ? error : nil)
        }
        session.presentationContextProvider = anchor
        // Closes the page when the app gives up the sign-in.
        defer { session.cancel() }
        if !session.start() { answer.finish(throwing: CannotOpen()) }
        do {
            for try await callback in answers { return callback }
            return nil
        } catch ASWebAuthenticationSessionError.canceledLogin {
            return nil
        }
    }
}

private final class Anchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let window: UIWindow

    init(window: UIWindow) { self.window = window }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}
