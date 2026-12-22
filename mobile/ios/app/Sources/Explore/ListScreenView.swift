import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

/// A list with its search field and chips, or with the query of the user.
struct ListScreenView: View {
    @Bindable var screen: ListScreen
    let place: Place

    var body: some View {
        Group {
            if screen.query == nil {
                ListRows(screen: screen, place: place)
            } else {
                ListRows(screen: screen, place: place)
                    .searchable(
                        text: $screen.searchText, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text(screen.list.searchPrompt)
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        }
        .whileVisible { await screen.keepFresh() }
        .navigationTitle(screen.list.title)
    }
}

/// Apart from the search field, so that typing does not build the rows again.
private struct ListRows: View {
    let screen: ListScreen
    let place: Place
    private var reading = Reading()

    init(screen: ListScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        let contents = screen.contents(installation: place.name, reading.context)
        RowsList(rows: screen.rows, contents: contents, edit: edit) { row in
            OpenRow(row: row.row) { place.open(row, of: screen.list) }
        } header: {
            Section {
                SearchNote(screen: screen)
                QueryLine(text: screen.text, edit: edit)
                if let query = screen.query { Filters(screen: screen, query: query) } else { customQuery }
            }
            .listRowBackground(Palette.surface)
        }
    }

    private var customQuery: some View {
        FlowLayout(spacing: Spacing.medium, lineSpacing: Spacing.small) {
            Text("Custom query").font(TypeScale.label)
            Button("Reset filters") { screen.resetFilters() }
                .buttonStyle(.borderless)
                .font(TypeScale.label)
                .foregroundStyle(Palette.brand)
        }
    }

    private func edit() { place.screens.openEditor(screen.text, in: place.tab) }
}

private struct SearchNote: View {
    let screen: ListScreen

    var body: some View {
        if screen.query != nil, let note = screen.searchNote {
            Text(note).font(TypeScale.caption).foregroundStyle(Palette.muted)
        }
    }
}

/// What the server is asked. A tap opens it as text.
struct QueryLine: View {
    let text: String
    let edit: () -> Void

    var body: some View {
        Button {
            edit()
        } label: {
            HStack(spacing: Spacing.small) {
                VStack(alignment: .leading, spacing: Spacing.xsmall) {
                    Text("Query").font(TypeScale.caption).foregroundStyle(Palette.muted)
                    Text(verbatim: text)
                        .font(TypeScale.caption.monospaced())
                        .foregroundStyle(Palette.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "pencil").foregroundStyle(Palette.brand).accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityHint("Edit query")
    }
}

private struct Filters: View {
    let screen: ListScreen
    let query: ExploreQuery

    var body: some View {
        FlowLayout(spacing: Spacing.small, lineSpacing: Spacing.small) {
            if let scope = query.scope {
                Button {
                    screen.removeScope()
                } label: {
                    HStack(spacing: Spacing.xsmall) {
                        Text(verbatim: scope.label)
                        Image(systemName: "xmark")
                    }
                }
                .accessibilityLabel(Text(verbatim: "Remove \(scope.label)"))
            }
            ForEach(screen.list.groups, id: \.title) { group in
                ChoiceMenu(
                    name: group.title, choices: [group.none] + group.choices.map(\.title), text: { $0 },
                    chosen: Binding(
                        get: { query.choices[group.title] ?? group.none },
                        set: { screen.choose($0, in: group.title) }),
                    none: group.none)
            }
            if let time = query.time { TimeMenu(time: time) { screen.setTime($0) } }
        }
        .buttonStyle(.bordered)
        .font(TypeScale.label)
    }
}
