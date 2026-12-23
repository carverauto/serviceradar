import Foundation
import Observation
import ServiceRadarCameras
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// The list of cameras with its chips, its search field and the stills.
@MainActor @Observable
public final class CameraListScreen: ScreenModel {
    public let rows: RowList
    public private(set) var query = CameraQuery()
    /// What the user typed. A search starts when they stop for a moment.
    public var searchText = "" { didSet { search() } }

    @ObservationIgnored private let source: ExploreSource
    @ObservationIgnored private let cameras: CameraSource
    @ObservationIgnored private var isOpen = false
    @ObservationIgnored private var isVisible = false
    /// Goes up each time the user comes to the screen.
    @ObservationIgnored private var visits = 0
    @ObservationIgnored private var tiles: [String] = []
    /// Of all rows that were here, so that a filter does not take the other choices away.
    @ObservationIgnored private var vendors: Set<String> = []
    @ObservationIgnored private var pause: Task<Void, Never>?

    init(source: ExploreSource, cameras: CameraSource) {
        self.source = source
        self.cameras = cameras
        rows = source.rowList()
    }

    /// From left to right.
    public var groups: [ChipGroup] { query.groups(vendors: vendors.union(shownVendors)) }

    private var shownVendors: Set<String> { Set(rows.results.pages.flatMap(\.rows).compactMap(cameraVendor)) }

    /// Loads the rows and the stills, and loads them again as they get old, until the calling task is cancelled.
    /// For use while the screen is visible.
    public func keepFresh() async {
        visits += 1
        let visit = visits
        isVisible = true
        if !isOpen {
            isOpen = true
            ask()
        }
        await everySecond(source.time) {
            rows.refreshIfDue()
            cameras.stills.want(tiles, on: self)
        }
        // The user may be back already.
        guard visit == visits else { return }
        isVisible = false
        cameras.stills.leave(self)
    }

    /// The user sees the tiles of these cameras, by the keys of their rows, and no others.
    public func see(_ cameras: [String]) {
        tiles = cameras
        if isVisible { self.cameras.stills.want(tiles, on: self) }
    }

    /// Nil until the first answer.
    public func still(of row: ExploreRow) -> CameraStill? { row.key.flatMap(cameras.stills.still) }

    /// Nil takes the filter of the group away.
    public func choose(_ choice: String?, in group: String) { change { $0.choose(choice, in: group) } }

    public func contents(installation name: String, _ context: RowContext) -> ListContents {
        contents(installation: name, faultsFirst: false, context)
    }

    /// With `faultsFirst` the cameras that are not online stand before the others.
    public func contents(installation name: String, faultsFirst: Bool, _ context: RowContext) -> ListContents {
        let pages = rows.results.pages
        let all = RowPages.cameras.rows(pages, context)
        return ListContents(
            rows, faultsFirst ? ServiceRadarCameras.faultsFirst(all, pages: pages.map(\.rows.count)) : all,
            empty: CameraQuery.emptyText, refreshes: true, name: name, context)
    }

    /// Takes along what the user has typed.
    private func change(_ edit: (inout CameraQuery) -> Void = { _ in }) {
        pause?.cancel()
        var next = query
        next.setSearch(searchText)
        edit(&next)
        guard next != query else { return }
        query = next
        ask()
    }

    private func search() {
        pause?.cancel()
        pause = Task {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            change()
        }
    }

    private func ask() {
        vendors.formUnion(shownVendors)
        let text = query.text
        Task { await rows.open(text, pageSize: CameraQuery.pageSize) }
    }
}
