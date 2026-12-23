import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

/// A list with its search field and chips, or with the query of the user.
struct ListScreenView: View {
    @Bindable var screen: ListScreen
    let place: Place

    /// Not when another screen leads back.
    private var isFirst: Bool { place.screens.first(of: place.tab) == .list(screen) }

    var body: some View {
        ListRows(screen: screen, place: place, isFirst: isFirst)
            .whileVisible { await screen.keepFresh() }
            .modifier(ListTitle(title: title, isFirst: isFirst))
            .toolbar {
                TopButton {
                    Button("Edit query", systemImage: "chevron.left.forwardslash.chevron.right") {
                        place.screens.openEditor(screen.text, in: place.tab)
                    }
                }
            }
    }

    /// The tab Alerts has only the open ones.
    private var title: String { screen.list == .alerts ? "All alerts" : screen.list.title }
}

private struct ListTitle: ViewModifier {
    let title: String
    let isFirst: Bool

    func body(content: Content) -> some View {
        if isFirst {
            content.firstPage(title)
        } else {
            content.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// The rows of a list below its search field and its filters.
struct ListRows: View {
    let screen: ListScreen
    let place: Place
    let isFirst: Bool
    @Environment(\.pageSide) private var side
    private var reading = Reading()

    init(screen: ListScreen, place: Place, isFirst: Bool) {
        self.screen = screen
        self.place = place
        self.isFirst = isFirst
    }

    var body: some View {
        let contents = screen.contents(installation: place.name, reading.context)
        RowsList(rows: screen.rows, contents: contents, edit: edit) { row in
            if screen.list == .alerts { alert(Alert(row.source)) } else { open(row) }
        } header: {
            Section {
                if isFirst { PageTitle(screen.list.title) }
                if screen.query != nil { ListSearch(screen: screen) }
                SearchNote(screen: screen)
                if let query = screen.query { ListFilters(screen: screen, query: query) } else { customQuery }
            }
            .pageRows()
            .listRowSeparator(.hidden)
        }
    }

    private func open(_ row: ExploreRow) -> some View {
        OpenRow(row: row.row) { place.open(row, of: screen.list) }
    }

    /// In the words of the tab Alerts.
    private func alert(_ alert: ServiceRadarExplore.Alert) -> some View {
        let context = reading.context
        let isOver = alert.status == .resolved
        return AlertLine(
            alert: alert,
            detail: isOver ? alert.endText : alert.stateText(me: place.screens.board.state.access.email, context),
            context: context, place: place, age: isOver ? alert.resolvedAt.map(context.point) : nil
        )
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
    }

    @ViewBuilder private var customQuery: some View {
        QueryLine(text: screen.text, edit: edit)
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

/// Apart from the rows, so that typing does not build them again.
struct ListSearch: View {
    @Bindable var screen: ListScreen
    var startsTyping = false

    var body: some View {
        SearchField(prompt: screen.list.searchPrompt, text: $screen.searchText, startsTyping: startsTyping)
    }
}

struct SearchNote: View {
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

struct ListFilters: View {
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
        .buttonStyle(.chip)
        .font(TypeScale.label)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
