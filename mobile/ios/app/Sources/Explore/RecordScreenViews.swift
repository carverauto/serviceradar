import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

/// A log, an event, a metric or a flow.
struct RecordScreenView: View {
    let screen: RecordScreen
    let place: Place
    private var reading = Reading()

    init(screen: RecordScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        let view = screen.list.record(screen.row, reading.context)
        List {
            Group {
                Section {
                    RowItem(row: view.summary).accessibilityElement(children: .combine)
                    FieldRows(fields: view.fields)
                }
                Section { RecordLinks(view: view, place: place) }
            }
            .listRowBackground(Palette.surface)
        }
        .screenBackground()
        .navigationTitle(view.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A trace, and its spans in the order they started.
struct TraceScreenView: View {
    let screen: TraceScreen
    let place: Place
    private var reading = Reading()

    init(screen: TraceScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        let view = screen.view(reading.context)
        content(view)
            .navigationTitle(view?.summary?.title ?? "Trace")
            .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func content(_ view: TraceView?) -> some View {
        if screen.trace.state == .empty {
            MessageView(
                symbol: "point.3.connected.trianglepath.dotted", title: "Trace",
                message: "This trace is not stored any more."
            ) {}
        } else {
            List {
                Group {
                    Section {
                        PartRows(part: screen.trace, name: place.name) { _ in
                            if let summary = view?.summary {
                                RowItem(row: summary).accessibilityElement(children: .combine)
                                FieldRows(fields: summary.fields)
                            }
                        }
                    }
                    if let view { spans(of: view) }
                    Section {
                        if place.access.canSee(.logs) {
                            LinkRow(title: "Logs of this trace") {
                                place.screens.openList(
                                    .logs, text: screen.logs(now: reading.context.now), in: place.tab)
                            }
                        }
                        PageRow(webPath: screen.webPath, place: place)
                    }
                }
                .listRowBackground(Palette.surface)
            }
            .screenBackground()
            .refreshable { await screen.trace.refresh() }
        }
    }

    private func spans(of view: TraceView) -> some View {
        Section {
            ForEach(Array(view.spans.enumerated()), id: \.offset) { _, span in DetailedRow(row: span) }
        } header: {
            if let note = view.note { Text(note).textCase(nil) }
        }
    }
}
