import ServiceRadarDesign
import SwiftUI

/// What the user searches for, at the top of a list.
struct SearchField: View {
    let prompt: String
    @Binding var text: String
    @FocusState private var isTyping: Bool
    var startsTyping = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").foregroundStyle(Palette.muted).accessibilityHidden(true)
            TextField("", text: $text, prompt: Text(prompt).foregroundStyle(Palette.muted))
                .font(TypeScale.body)
                .foregroundStyle(Palette.ink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($isTyping)
                .accessibilityLabel(prompt)
                .accessibilityAddTraits(.isSearchField)
            if !text.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { text = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(Palette.muted)
                    .frame(minWidth: 44, minHeight: 44)
            }
        }
        .padding(.leading, Spacing.medium)
        .padding(.trailing, text.isEmpty ? Spacing.medium : 0)
        .frame(minHeight: 50)
        .background(Palette.selected, in: .rect(cornerRadius: Radius.control))
        .contentShape(.rect)
        .onTapGesture { isTyping = true }
        .onAppear { if startsTyping { isTyping = true } }
    }
}
