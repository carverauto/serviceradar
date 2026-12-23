import ServiceRadarDesign
import ServiceRadarDrawing
import SwiftUI

/// The buttons at the bottom of the page of an alert. The menu has everything that has no button.
public struct AnswerBar<Menu: View>: View {
    let stage: AlertStage
    let busy: AlertAnswer?
    let isEnabled: Bool
    let onAnswer: (AlertAnswer) -> Void
    let menu: Menu
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    /// `busy` is the answer that is on its way to the server.
    public init(
        _ stage: AlertStage, busy: AlertAnswer? = nil, isEnabled: Bool = true,
        onAnswer: @escaping (AlertAnswer) -> Void, @ViewBuilder menu: () -> Menu
    ) {
        self.stage = stage
        self.busy = busy
        self.isEnabled = isEnabled
        self.onAnswer = onAnswer
        self.menu = menu()
    }

    public var body: some View {
        Group {
            if textSize.isAccessibilitySize {
                // Three rows of large text would hide the page, so the last answer shares its row with the menu.
                VStack(spacing: Spacing.betweenButtons) {
                    buttons(stage.answers.dropLast())
                    HStack(spacing: Spacing.betweenButtons) {
                        buttons(stage.answers.suffix(1))
                        more
                    }
                }
            } else {
                HStack(spacing: Spacing.betweenButtons) {
                    buttons(stage.answers[...])
                    more
                }
            }
        }
        .padding(.horizontal, side)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface)
        .overlay(alignment: .top) { Palette.line.frame(height: 0.5) }
    }

    private var more: some View {
        SwiftUI.Menu {
            menu
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .buttonStyle(RoundStyle(size: 56))
    }

    private func buttons(_ answers: ArraySlice<AlertAnswer>) -> some View {
        ForEach(answers, id: \.self) { button($0) }
    }

    @ViewBuilder private func button(_ answer: AlertAnswer) -> some View {
        let button = Button {
            onAnswer(answer)
        } label: {
            label(answer)
        }
        if answer == .snooze, stage == .open, !textSize.isAccessibilitySize {
            button.buttonStyle(RoundStyle(size: 56)).disabled(!isEnabled || busy != nil)
        } else {
            button
                .buttonStyle(PillStyle(answer == .acknowledge ? .answer : .second, fills: true, isBusy: busy == answer))
                .disabled(!isEnabled || busy.map { $0 != answer } ?? false)
        }
    }

    @ViewBuilder private func label(_ answer: AlertAnswer) -> some View {
        switch answer {
        case .acknowledge, .endSnooze: Text(answer.title)
        case .snooze:
            Label {
                Text(answer.title)
            } icon: {
                SnoozeSign(size: textSize.isAccessibilitySize ? 34 : 21)
            }
        case .resolve: Label(answer.title, systemImage: "checkmark")
        }
    }
}

/// Several alerts are on their way to the server, and can still be held back.
public struct UndoStrip: View {
    let alerts: Int
    let seconds: Int
    let onUndo: () -> Void
    @Environment(\.dynamicTypeSize) private var textSize

    public init(alerts: Int, seconds: Int, onUndo: @escaping () -> Void) {
        self.alerts = alerts
        self.seconds = seconds
        self.onUndo = onUndo
    }

    public var body: some View {
        let layout =
            textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: Spacing.medium))
        layout {
            Text(undoText(alerts: alerts, seconds: seconds, isShort: textSize.isAccessibilitySize))
                .font(TypeScale.detail.monospacedDigit())
                .accessibilityLabel(undoText(alerts: alerts, seconds: seconds))
                .frame(maxWidth: .infinity, alignment: .leading)
                // It would be read again each second.
                .accessibilityAddTraits(.updatesFrequently)
            Button("Undo", action: onUndo).font(TypeScale.label.bold()).frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 22)
        .padding(.vertical, textSize.isAccessibilitySize ? Spacing.small : 0)
        .frame(minHeight: 52)
        .foregroundStyle(Palette.canvas)
        .background(Palette.ink, in: .rect(cornerRadius: 26))
    }
}
