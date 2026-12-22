import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@Suite struct DocumentTests {
    static let site = "a1000000-0000-4000-8000-000000000001"
    static let closet = "a1000000-0000-4000-8000-000000000002"
    static let overview = "d1000000-0000-4000-8000-000000000001"
    static let template = "d1000000-0000-4000-8000-000000000002"

    /// Also covers documents that are added later, such as those the server's own tests write.
    @Test func everyExampleDecodes() throws {
        #expect(!examples.isEmpty)
        for (name, document) in examples.sorted(by: { $0.key < $1.key }) {
            switch name {
            case _ where name.hasPrefix("dashboards_search"): _ = try SearchPage(document: document)
            case _ where name.hasPrefix("dashboards_"): _ = try FolderPage(document: document)
            case _ where name.hasPrefix("dashboard"): _ = try Dashboard(document: document)
            case _ where name.hasPrefix("panel_"): _ = try PanelResult(document: document)
            case _ where name.hasPrefix("srql"): _ = try SRQLResult(document: document)
            default: Issue.record("\(name) is not a known document")
            }
        }
    }

    @Test func theRootKeepsWhatIsWellFormed() throws {
        let page = try FolderPage(document: example("dashboards_root"))
        #expect(page.folder == nil && page.breadcrumbs.isEmpty && page.templates.isEmpty)
        #expect(page.folders.map(\.title) == ["SITE01"])
        #expect(page.dashboards.map(\.id) == ["example-package"])
        #expect(page.dashboards.first?.type == .package)
        #expect(page.next == 1)

        let favorite = try #require(page.favorites.first)
        #expect(favorite.type == .authored && favorite.id == Self.overview)
        #expect(favorite.isFavorite && !favorite.isTemplate)
        #expect(favorite.description == "Links and hosts")
        #expect(favorite.path.map(\.id) == [Self.site])
        #expect(favorite.webPath == "/dashboard/\(Self.overview)")
    }

    @Test func aFolderListsTheTemplatesThatApplyToIt() throws {
        let page = try FolderPage(document: example("dashboards_folder"))
        #expect(page.folder?.title == "Closet 1")
        #expect(page.breadcrumbs.map(\.id) == [Self.site, Self.closet])
        #expect(page.templates.map(\.folderID) == [Self.closet])
        #expect(page.templates.allSatisfy { $0.isTemplate && !$0.isFavorite })
        #expect(page.next == nil)
    }

    @Test func searchResultsCarryTheirPath() throws {
        let page = try SearchPage(document: example("dashboards_search"))
        #expect(page.folders.map(\.path) == page.dashboards.map(\.path))
        #expect(page.folders.first?.path.map(\.title) == ["SITE01"])
        #expect(page.next == 3)
    }

    @Test func aDashboardKeepsWhatIsNewerThanThisApp() throws {
        let dashboard = try Dashboard(document: example("dashboard"))
        #expect(dashboard.id == Self.template && dashboard.isTemplate && !dashboard.isFavorite)
        #expect(dashboard.folder?.id == Self.closet)
        #expect(dashboard.folder?.path.map(\.title) == ["SITE01", "Closet 1"])

        #expect(dashboard.variables.map(\.name) == ["host", "limit", "later"])
        #expect(dashboard.variables.map(\.type) == [.string, .integer, .string])
        #expect(dashboard.variables.map(\.options) == [["host01", "host02"], [], []])
        #expect(dashboard.variables.map(\.defaultValue) == ["host01", "10", ""])

        // The panel without a layout is malformed.
        #expect(dashboard.panels.map(\.title) == ["Hosts", "States", "Newer panel"])
        #expect(dashboard.panels.map(\.type) == ["stat", "status_list", "added_later"])
        #expect(dashboard.panels.map(\.refreshSeconds) == [30, nil, nil])
        #expect(dashboard.panels[1].layout.place == [3, 0, 9, 6])
    }

    @Test func theFirstOfTwoVariablesWithOneNameCounts() throws {
        let variables = ["1", "2"].map {
            #"{"name":"limit","label":"","type":"integer","options":[],"default":"\#($0)"}"#
        }
        let text = """
            {"id":"d","title":"","description":null,"favorite":false,"template":false,"web_path":"/dashboard/d",
             "folder":null,"panels":[],"variables":[\(variables.joined(separator: ","))]}
            """
        #expect(try Dashboard(document: Data(text.utf8)).variables.map(\.defaultValue) == ["1"])
    }

    @Test(arguments: ["", "[]", "{}", "<html>", #"{"folders":{},"dashboards":[],"next_page":null}"#])
    func anotherDocumentIsAnUnexpectedAnswer(text: String) {
        let error = APIError.unexpected(status: nil)
        #expect(throws: error) { try FolderPage(document: Data(text.utf8)) }
        #expect(throws: error) { try SearchPage(document: Data(text.utf8)) }
        #expect(throws: error) { try Dashboard(document: Data(text.utf8)) }
        #expect(throws: error) { try PanelResult(document: Data(text.utf8)) }
        #expect(throws: error) { try SRQLResult(document: Data(text.utf8)) }
    }
}
