import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

/// The rows of a query page by page, with what there is to say about them.
struct RowsList<Item: View, Header: View>: View {
    let rows: RowList
    let contents: ListContents
    /// Opens the query as text.
    let edit: () -> Void
    @ViewBuilder let item: (ExploreRow) -> Item
    @ViewBuilder let header: () -> Header

    var body: some View {
        List {
            header()
            Section {
                notes
                if let message = contents.message { Problem(text: message, retry: retry) }
                if contents.canEdit { LinkRow(title: "Edit query") { edit() } }
                ForEach(contents.rows) { item($0) }
            }
            .pageRows()
            .listSectionSeparator(.hidden)
            if contents.hasMore { NextPage(list: rows.results) }
        }
        .screenBackground()
        .overlay {
            if contents.isLoading { ProgressView().accessibilityLabel("Loading") }
        }
        .refreshable { await rows.refresh() }
        .notice(contents.failure, retry: retry)
    }

    @ViewBuilder private var notes: some View {
        if contents.age != nil || !contents.notes.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.xsmall) {
                if let age = contents.age { Text(age) }
                ForEach(contents.notes, id: \.self) { Text($0) }
            }
            .font(TypeScale.caption)
            .foregroundStyle(Palette.muted)
            .listRowSeparator(.hidden)
        }
    }

    private var retry: (() -> Void)? { contents.canRetry ? { Task { await rows.retry() } } : nil }
}

/// All interfaces of a device.
struct InterfacesView: View {
    let screen: InterfacesScreen
    let place: Place
    private var reading = Reading()

    init(screen: InterfacesScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        RowsList(
            rows: screen.rows, contents: screen.contents(installation: place.name, reading.context),
            edit: edit
        ) { row in
            OpenRow(row: row.row) { place.screens.openInterface(row.source, of: screen.uid, in: place.tab) }
        } header: {
        }
        .whileVisible { await screen.keepFresh() }
        .navigationTitle("Interfaces")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func edit() { place.screens.openEditor(screen.rows.text, in: place.tab) }
}

/// The answer to a query that has no list of its own.
struct ResultScreenView: View {
    let screen: ResultScreen
    let place: Place
    private var reading = Reading()

    init(screen: ResultScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        let (chart, contents) = screen.contents(installation: place.name, reading.context)
        RowsList(rows: screen.rows, contents: contents, edit: edit) { row in
            DetailedRow(row: row.row)
        } header: {
            Section {
                QueryLine(text: screen.text, edit: edit)
                if let chart { LineChartView(chart: chart) }
            }
            .pageRows()
        }
        .task { await screen.load() }
        .navigationTitle("Query result")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func edit() { place.screens.openEditor(screen.text, in: place.tab) }
}
