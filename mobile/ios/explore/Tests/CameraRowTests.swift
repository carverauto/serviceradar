import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@testable import ServiceRadarExplore

@Suite struct CameraRowTests {
    private func rows(_ states: [String]) -> [ExploreRow] {
        RowPages.cameras.rows(states.map { ["availability_status": .string($0)] }, context)
    }

    /// Another page must not move the cameras that the user looks at.
    @Test func camerasThatAreNotOnlineStandFirstOnTheirPage() {
        let pages = [["online", "", "degraded", "offline", "online"], ["online", "offline"]]
        func order(_ pages: [[String]]) -> [String?] {
            faultsFirst(rows(pages.flatMap(\.self)), pages: pages.map(\.count)).map(\.row.value)
        }
        let first = ["Offline", "Unknown", "Degraded", "Online", "Online"]
        #expect(order([pages[0]]) == first)
        #expect(order(pages) == first + ["Offline", "Online"])
    }

    @Test(
        arguments: [
            (["online", "offline", "unavailable"], false, "2 of 3 cameras are offline"),
            (["online", "offline"], true, "1 of the first 2 cameras is offline"),
            (["online", "online"], true, "The first 2 cameras are online"),
            (["healthy"], false, "The camera is online"),
            ([], false, nil),
        ] as [([String], Bool, String?)])
    func theSentenceIsAboutTheCamerasThatAreKnown(states: [String], hasMore: Bool, sentence: String?) {
        #expect(CameraTally(of: rows(states), hasMore: hasMore)?.sentence(context.formats) == sentence)
    }
}
