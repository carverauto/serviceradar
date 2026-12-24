import Accessibility
import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI
import UIKit

/// A query as text, with words that fit above the keyboard.
struct EditorView: View {
    @Bindable var editor: EditorScreen
    let place: Place

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            QueryTextView(text: $editor.text, cursor: $editor.cursor)
                .padding(Spacing.small)
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.control))
                .overlay { RoundedRectangle(cornerRadius: Radius.control).strokeBorder(Palette.outline) }
            if let problem = editor.problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(TypeScale.label)
                    .foregroundStyle(Status.critical.foreground)
            }
            FlowLayout(spacing: Spacing.small, lineSpacing: Spacing.small) {
                Button("Run") {
                    // iOS 27 opens the keyboard again when the user comes back, but then over these buttons.
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    place.screens.run(editor, in: place.tab)
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(Palette.onBrand)
                Button("Copy") { UIPasteboard.general.string = editor.text }
                SaveQueryButton(saved: editor.saved, text: editor.text)
            }
            .buttonStyle(.bordered)
            if !editor.suggestions.isEmpty { suggestions }
        }
        .padding(Spacing.medium)
        .background(Palette.canvas)
        .onAppear { editor.load() }
        .onChange(of: editor.problem) {
            if let problem = editor.problem { AccessibilityNotification.Announcement(problem).post() }
        }
        .navigationTitle("SRQL query")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var suggestions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.small) {
                ForEach(editor.suggestions, id: \.self) { word in
                    Button {
                        editor.accept(word)
                    } label: {
                        Text(verbatim: word).font(TypeScale.label.monospaced())
                    }
                }
            }
            .buttonStyle(.bordered)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
