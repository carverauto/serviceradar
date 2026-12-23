import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// For how long nobody is told about an alert.
struct SnoozeSheet: View {
    /// The device of the alert.
    let name: String?
    let choose: (SnoozeTime) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    private var reading = Reading()

    init(name: String?, choose: @escaping (SnoozeTime) -> Void) {
        self.name = name
        self.choose = choose
    }

    var body: some View {
        QuestionSheet(
            title: "Snooze \(name ?? "this alert")",
            message: "You are not notified about this alert until then. It stays in the list, and you can end the "
                + "snooze there."
        ) {
            let column = GridItem(.flexible(), spacing: Spacing.betweenButtons)
            LazyVGrid(
                columns: textSize.isAccessibilitySize ? [column] : [column, column], spacing: Spacing.betweenButtons
            ) {
                ForEach(SnoozeTime.allCases, id: \.self) { time in button(time) }
            }
            Button("Cancel") { dismiss() }.buttonStyle(PillStyle(.second, fills: true))
        }
    }

    private func button(_ time: SnoozeTime) -> some View {
        let context = reading.context
        return Button {
            dismiss()
            choose(time)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(time.label).font(TypeScale.button)
                Text("until \(context.moment(context.now + time.length))")
                    .font(TypeScale.detail).foregroundStyle(Palette.muted)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                    .minimumScaleFactor(0.8)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 74, alignment: .leading)
            .background(Palette.selected, in: .rect(cornerRadius: Radius.control))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// Asked before an alert is resolved while its device is offline.
private struct ResolveSheet: View {
    let question: ResolveQuestion
    let answer: (Bool) -> Void

    var body: some View {
        QuestionSheet(title: question.title, message: question.message) {
            Button("Resolve anyway") { answer(true) }.buttonStyle(PillStyle(.second, fills: true))
            Button("Keep it open") { answer(false) }.buttonStyle(PillStyle(.answer, fills: true))
        }
    }
}

/// A sheet as high as its words and buttons.
private struct QuestionSheet<Buttons: View>: View {
    let title: String
    let message: String
    @ViewBuilder let buttons: () -> Buttons
    @State private var height: CGFloat = 320
    @Environment(\.pageSide) private var side

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).narrow(.bandTitle).accessibilityAddTraits(.isHeader)
                Text(message).font(TypeScale.detail).foregroundStyle(Palette.muted)
                VStack(spacing: Spacing.betweenButtons) { buttons() }.padding(.top, Spacing.small)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, side)
            .padding(.top, 28)
            .padding(.bottom, Spacing.small)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.height
            } action: {
                height = $0
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .foregroundStyle(Palette.ink)
        .background(Palette.surface)
        .presentationDetents([.height(height)])
        .presentationCornerRadius(Radius.sheet)
        .presentationBackground(Palette.surface)
    }
}

extension View {
    /// The questions and answers that belong to no page of their own.
    func answers(_ screens: Screens, installation name: String) -> some View {
        modifier(Answers(screens: screens, name: name))
    }
}

private struct Answers: ViewModifier {
    let screens: Screens
    /// The installation's.
    let name: String
    private var reading = Reading()

    init(screens: Screens, name: String) {
        self.screens = screens
        self.name = name
    }

    func body(content: Content) -> some View {
        content
            .sheet(
                isPresented: Binding(
                    get: { screens.question != nil }, set: { if !$0 { screens.answerQuestion(resolve: false) } })
            ) {
                if let question = screens.question {
                    ResolveSheet(question: question) { screens.answerQuestion(resolve: $0) }.pageSides()
                }
            }
            .alert(
                "Favorite not saved", isPresented: .constant(screens.favoriteNotSaved != nil),
                presenting: screens.favoriteNotSaved
            ) { _ in
                Button("OK") { screens.dismissFavoriteNotSaved() }
            } message: { error in
                Text(error.message(for: name))
            }
            // The user is not on the page of the alert.
            .alert(
                Text(verbatim: screens.alertResult?.title ?? ""), isPresented: .constant(screens.alertResult != nil),
                presenting: screens.alertResult
            ) { _ in
                Button("OK") { screens.dismissAlertResult() }
            } message: { result in
                Text(result.message(installation: name, reading.context))
            }
    }
}
