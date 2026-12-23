/// What a user can do with the app. The raw values are the IDs in `mobile/features.json`.
public enum Feature: String, CaseIterable, Sendable {
    case manageInstallations = "installations.manage"
    case browserSignIn = "signin.browser"
    case sessionEnd = "session.end"
    case appLock = "app.lock"

    /// Unfinished features. A store build does not offer them.
    public static let unreleased: Set<Feature> = []
}
