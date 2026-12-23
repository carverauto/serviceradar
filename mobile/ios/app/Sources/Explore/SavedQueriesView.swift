import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

/// The queries that the user has saved on this device.
struct SavedQueriesView: View {
    let saved: SavedQueryStore
    let place: Place
    @State private var renamed: SavedQuery?
    @State private var isRenaming = false
    @State private var name = ""
    @State private var toDelete: SavedQuery?
    @State private var isDeleting = false
    @State private var problem: String?

    var body: some View {
        content
            .onAppear { saved.load() }
            .navigationTitle("Saved queries")
            .navigationBarTitleDisplayMode(.inline)
            .alert("Rename", isPresented: $isRenaming, presenting: renamed) { query in
                TextField("Name", text: $name)
                Button("Rename") { show(saved.rename(query, to: name)) }
                Button("Cancel", role: .cancel) {}
            }
            .alert(
                Text(verbatim: "Delete the saved query \"\(toDelete?.name ?? "")\"?"), isPresented: $isDeleting,
                presenting: toDelete
            ) { query in
                Button("Delete", role: .destructive) { show(saved.delete(query)) }
                Button("Cancel", role: .cancel) {}
            }
            .notSavedAlert($problem)
    }

    @ViewBuilder private var content: some View {
        if saved.isUnreadable {
            MessageView(symbol: "bookmark", title: "Saved queries", message: "Saved queries cannot be read.") {
                Button("Delete all", role: .destructive) { saved.deleteAll() }
            }
        } else if let queries = saved.queries?.all, !queries.isEmpty {
            List {
                ForEach(queries) { row($0) }.listRowBackground(Palette.surface)
            }
            .screenBackground()
        } else {
            MessageView(
                symbol: "bookmark", title: "Saved queries",
                message: "No saved queries yet. Write a query and save it to see it here."
            ) {}
        }
    }

    private func row(_ query: SavedQuery) -> some View {
        Button {
            place.screens.openQuery(query.text, in: place.tab)
        } label: {
            VStack(alignment: .leading, spacing: Spacing.xsmall) {
                Text(verbatim: query.name).font(TypeScale.body).foregroundStyle(Palette.ink)
                Text(verbatim: query.text)
                    .font(TypeScale.caption.monospaced())
                    .foregroundStyle(Palette.muted)
                    .lineLimit(2)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .swipeActions {
            deleteButton(query).tint(Status.critical.foreground)
            renameButton(query).tint(Palette.brand)
        }
        .contextMenu {
            renameButton(query)
            deleteButton(query)
        }
    }

    private func renameButton(_ query: SavedQuery) -> some View {
        Button("Rename", systemImage: "pencil") {
            name = query.name
            renamed = query
            isRenaming = true
        }
    }

    private func deleteButton(_ query: SavedQuery) -> some View {
        Button("Delete", systemImage: "trash") {
            toDelete = query
            isDeleting = true
        }
    }

    private func show(_ answer: SavedQueryStore.Answer) {
        problem = answer == .nameIsTaken ? "Another saved query has this name." : answer.message
    }
}

/// Asks for a name, and once more when a query has it already.
struct SaveQueryButton: View {
    let saved: SavedQueryStore
    let text: String
    @State private var name = ""
    @State private var isNaming = false
    @State private var isReplacing = false
    @State private var problem: String?

    var body: some View {
        Button("Save") { isNaming = true }
            .disabled(text.allSatisfy(\.isWhitespace))
            .alert("Save", isPresented: $isNaming) {
                TextField("Name", text: $name)
                Button("Save") { save(replacing: false) }
                Button("Cancel", role: .cancel) {}
            }
            .alert(
                Text(verbatim: "Replace the saved query \"\(SavedQueries.name(name) ?? name)\"?"),
                isPresented: $isReplacing
            ) {
                Button("Replace", role: .destructive) { save(replacing: true) }
                Button("Cancel", role: .cancel) {}
            }
            .notSavedAlert($problem)
    }

    private func save(replacing: Bool) {
        let answer = saved.save(text, as: name, replacing: replacing)
        isReplacing = answer == .nameIsTaken
        problem = answer.message
        if answer == .saved { name = "" }
    }
}

extension View {
    /// Says why the last change of the saved queries is not on this device.
    fileprivate func notSavedAlert(_ problem: Binding<String?>) -> some View {
        alert(
            "Not saved",
            isPresented: Binding(get: { problem.wrappedValue != nil }, set: { if !$0 { problem.wrappedValue = nil } }),
            presenting: problem.wrappedValue
        ) { _ in
            Button("OK") {}
        } message: {
            Text($0)
        }
    }
}
