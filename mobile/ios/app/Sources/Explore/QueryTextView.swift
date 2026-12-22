import ServiceRadarDesign
import SwiftUI
import UIKit

/// The text of a query. SwiftUI's own editor turns quotes into curly ones, which are not quotes to the
/// server.
struct QueryTextView: UIViewRepresentable {
    @Binding var text: String
    /// As the number of UTF-16 units before it.
    @Binding var cursor: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = StartingTextView()
        view.delegate = context.coordinator
        view.autocapitalizationType = .none
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.font = UIFontMetrics(forTextStyle: .body)
            .scaledFont(for: .monospacedSystemFont(ofSize: 17, weight: .regular))
        view.adjustsFontForContentSizeCategory = true
        view.textColor = UIColor(Palette.ink)
        view.backgroundColor = .clear
        view.accessibilityLabel = "Query"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard view.text != text else { return }
        // Only a change that the user did not type, such as an accepted word.
        coordinator.isUpdating = true
        view.text = text
        view.selectedRange = NSRange(location: min(cursor, text.utf16.count), length: 0)
        coordinator.isUpdating = false
    }

    /// Takes the room there is, and scrolls in it.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: QueryTextView
        var isUpdating = false

        init(_ parent: QueryTextView) { self.parent = parent }

        func textViewDidChange(_ view: UITextView) {
            parent.text = view.text
            parent.cursor = NSMaxRange(view.selectedRange)
        }

        func textViewDidChangeSelection(_ view: UITextView) {
            // The new text follows in the next call when the user types.
            if !isUpdating, view.text == parent.text { parent.cursor = NSMaxRange(view.selectedRange) }
        }
    }
}

/// Ready to type in when the user gets there the first time.
private final class StartingTextView: UITextView {
    private var hasStarted = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !hasStarted else { return }
        hasStarted = true
        becomeFirstResponder()
    }
}
