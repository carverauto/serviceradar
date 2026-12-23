import ServiceRadarCore

/// A folder as a step of a path or a breadcrumb.
public struct FolderLink: Decodable, Hashable, Sendable {
    public let id: String
    public let title: String
}

public struct Folder: Decodable, Equatable, Sendable {
    public let id: String
    public let title: String
    @LenientList public var path: [FolderLink]
}

public enum DashboardType: String, Codable, Sendable {
    case authored
    /// Runs in the browser. The app shows one that also has a mobile view.
    case package
}

public struct DashboardEntry: Decodable, Equatable, Sendable {
    public let type: DashboardType
    public let id: String
    public let title: String
    public let description: String?
    public fileprivate(set) var isFavorite: Bool
    public let isTemplate: Bool
    /// The folder to open a template at.
    public let folderID: String?
    @LenientList public var path: [FolderLink]
    /// The page in the web interface. `InstallationAddress.pageURL` makes it an address.
    public let webPath: String

    private let native: Bool?

    /// Whether this app can show it. If not, the browser can.
    public var opensInApp: Bool { type == .authored || native == true }

    private enum CodingKeys: String, CodingKey {
        case type, id, title, description, native
        case isFavorite = "favorite"
        case isTemplate = "template"
        case folderID = "folderId"
        case path, webPath
    }
}

/// One page of a folder, or of the root when `folder` is nil.
public struct FolderPage: ServerDocument, ResultPage, Equatable {
    public let folder: FolderLink?
    /// From the root to this folder.
    @LenientList public var breadcrumbs: [FolderLink]
    @LenientList public var folders: [Folder]
    @LenientList public var dashboards: [DashboardEntry]
    @LenientList public var templates: [DashboardEntry]
    /// Only at the root.
    @LenientList public var favorites: [DashboardEntry]
    /// Pages count from 0, so a page after this one is never 0 or less.
    public var next: Int? { nextPage.flatMap { $0 > 0 ? $0 : nil } }
    private let nextPage: Int?

    private enum CodingKeys: String, CodingKey {
        case folder, breadcrumbs, folders, dashboards, templates, favorites, nextPage
    }

    /// The page after the user changed a favorite. One that is new at the root comes with the next
    /// refresh.
    public func with(favorite isFavorite: Bool, _ type: DashboardType, id: String) -> Self {
        var page = self
        page.dashboards = dashboards.with(favorite: isFavorite, type, id: id)
        page.templates = templates.with(favorite: isFavorite, type, id: id)
        page.favorites = favorites.with(favorite: isFavorite, type, id: id).filter(\.isFavorite)
        return page
    }
}

public struct SearchPage: ServerDocument, ResultPage, Equatable {
    @LenientList public var folders: [Folder]
    @LenientList public var dashboards: [DashboardEntry]
    /// Pages count from 0, so a page after this one is never 0 or less.
    public var next: Int? { nextPage.flatMap { $0 > 0 ? $0 : nil } }
    private let nextPage: Int?

    private enum CodingKeys: String, CodingKey {
        case folders, dashboards, nextPage
    }

    public func with(favorite isFavorite: Bool, _ type: DashboardType, id: String) -> Self {
        var page = self
        page.dashboards = dashboards.with(favorite: isFavorite, type, id: id)
        return page
    }
}

extension [DashboardEntry] {
    fileprivate func with(favorite isFavorite: Bool, _ type: DashboardType, id: String) -> Self {
        map { entry in
            var entry = entry
            if entry.type == type, entry.id == id { entry.isFavorite = isFavorite }
            return entry
        }
    }
}
