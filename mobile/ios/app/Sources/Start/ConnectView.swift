import Accessibility
import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

/// The user enters the address of an installation.
struct ConnectView: View {
    @Bindable var model: AppModel
    @FocusState private var isTyping: Bool
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.pageSide) private var side
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isChecking: Bool {
        if case .checking = model.state { return true }
        return false
    }

    private var failure: (title: String, message: String)? {
        guard case .failed(let failure, let step) = model.state else { return nil }
        return (failure.title, failure.message(for: step.name))
    }

    private var problem: String? { model.addressProblem?.message ?? failure?.message }
    private var isFirst: Bool { model.list.active == nil }

    /// The bar has only the way back.
    private var hasBar: Bool { isChecking || !isFirst }

    /// The large mark needs the room that the keyboard, a problem or large text takes.
    private var isSmall: Bool {
        isTyping || isChecking || problem != nil || !isFirst || textSize.isAccessibilitySize || height == .compact
    }

    var body: some View {
        NavigationStack {
            page
                .background(Palette.canvas)
                // For the status bar, which stands on the green field.
                .toolbarColorScheme(.dark, for: .navigationBar)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if hasBar {
                        ToolbarItem(placement: .topBarTrailing) { Button("Cancel") { model.cancelAdding() } }
                    }
                }
        }
        .onChange(of: problem) {
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
    }

    private var page: some View {
        GeometryReader { screen in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    StartField(isSmall: isSmall, hasBar: hasBar, height: screen.size.height * 0.62)
                    form.frame(maxWidth: 420 + 2 * side, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(reduceMotion ? nil : .spring(duration: 0.35), value: isSmall)
            }
            .fullWidth()
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let failure {
                Text(failure.title).narrow(.pageTitle).accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, Spacing.medium)
            } else if !isFirst {
                Text("Add installation").narrow(.pageTitle).accessibilityAddTraits(.isHeader)
                    .padding(.bottom, Spacing.medium)
            }
            Text("Address of your installation").font(TypeScale.label.weight(.semibold))
                .accessibilityHidden(true)
                .padding(.bottom, Spacing.small)
            input
            if let problem {
                Label(problem, systemImage: "xmark.circle.fill")
                    .font(TypeScale.label)
                    .foregroundStyle(Status.critical.foreground)
                    .padding(.top, 10)
            } else {
                Text("The address you use to open ServiceRadar in the browser.")
                    .font(TypeScale.detail)
                    .foregroundStyle(Palette.muted)
                    .padding(.top, 10)
            }
            Button(isChecking ? "Checking the address" : "Connect") {
                isTyping = false
                model.connect()
            }
            .buttonStyle(PillStyle(model.addressInput.isEmpty ? .second : .main, fills: true, isBusy: isChecking))
            .disabled(model.addressInput.isEmpty)
            .padding(.top, Spacing.medium)
        }
        .padding(.horizontal, side)
        .padding(.top, 28)
        .padding(.bottom, Spacing.large)
    }

    private var input: some View {
        TextField("serviceradar.example.com", text: $model.addressInput)
            .keyboardType(.URL)
            .textContentType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .onSubmit { model.connect() }
            .focused($isTyping)
            .disabled(isChecking)
            .font(TypeScale.body)
            .accessibilityLabel("Address of your installation")
            .padding(.horizontal, Spacing.medium)
            .frame(minHeight: 54)
            .background(Palette.surface, in: .rect(cornerRadius: Radius.control))
            .overlay {
                RoundedRectangle(cornerRadius: Radius.control)
                    .strokeBorder(
                        problem == nil ? Palette.outline : Status.critical.foreground, lineWidth: problem == nil ? 1 : 2
                    )
            }
            .contentShape(.rect)
            .onTapGesture { isTyping = true }
    }
}

/// The mark and the name of the app on green. While it is large, the mark runs off the screen.
private struct StartField: View {
    let isSmall: Bool
    let hasBar: Bool
    /// Of the large one.
    let height: CGFloat
    /// The height of the navigation bar, which has no title here.
    private static let bar: CGFloat = 44
    @State private var turn = Angle.degrees(-360)
    @Environment(\.pageSide) private var side
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        StateField(.calm) {
            if isSmall {
                HStack(spacing: Spacing.medium) {
                    BrandMark(.field, size: 56)
                    Text("ServiceRadar").narrow(.smallFault).accessibilityAddTraits(.isHeader)
                }
                .padding(.horizontal, side)
                // Like the button, it has the height of the bar in all text sizes.
                .dynamicTypeSize(...DynamicTypeSize.xLarge)
                // Beside the button in the bar.
                .padding(.top, hasBar ? -Self.bar : 0)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("ServiceRadar").narrow(.verdict).accessibilityAddTraits(.isHeader)
                    Text("Know what broke, and what broke first.").font(TypeScale.body)
                        .foregroundStyle(Palette.Field.muted)
                }
                .padding(.horizontal, side)
                .frame(maxWidth: .infinity, minHeight: height, alignment: .bottomLeading)
                .background(alignment: .top) { mark }
            }
        }
    }

    private var mark: some View {
        GeometryReader { space in
            let size = min(space.size.width * 1.095, height + Self.bar - 90)
            BrandMark(.field, size: size, turn: turn)
                .position(x: space.size.width * 0.418, y: size / 2 - Self.bar)
        }
        .onAppear {
            if reduceMotion {
                turn = .zero
                return
            }
            withAnimation(.easeInOut(duration: 1.4)) { turn = .zero }
        }
    }
}
