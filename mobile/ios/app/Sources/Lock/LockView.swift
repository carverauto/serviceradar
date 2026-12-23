import Accessibility
import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarUI
import SwiftUI

/// What is in front of the app instead of its content.
struct LockView: View {
    let lock: AppLock

    var body: some View {
        ZStack {
            Palette.canvas.ignoresSafeArea()
            if lock.isLocked {
                MessageView(
                    title: "ServiceRadar is locked",
                    message: lock.problem?.message ?? "Use your face, fingerprint or device passcode to go on."
                ) {
                    Button("Unlock") { lock.unlock() }
                        .buttonStyle(PillStyle(.main, fills: true))
                }
            }
        }
        .tint(Palette.brand)
        .foregroundStyle(Palette.ink)
        .onChange(of: lock.problem) {
            if lock.isLocked, let problem = lock.problem {
                AccessibilityNotification.Announcement(problem.message).post()
            }
        }
    }
}

/// The app with its lock.
struct LockedRootView: View {
    let model: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        RootView(model: model)
            // For its views a locked app is in the background, where nothing loads.
            .environment(\.scenePhase, model.lock.isOpen ? scenePhase : .background)
            // For a new window that `LockCover` has not hidden yet.
            .opacity(model.lock.isLocked ? 0 : 1)
    }
}

/// Switches the lock on and off, and says when the app locks.
struct LockSetting: View {
    let lock: AppLock
    /// While the app is locked, `LockView` shows it.
    private var problem: LockProblem? { lock.isLocked ? nil : lock.problem }

    var body: some View {
        Section {
            Picker("App lock", selection: Binding(get: { lock.delay }, set: { lock.change(to: $0) })) {
                ForEach(AppLock.choices, id: \.self) { Text($0.title).tag($0) }
            }
            .font(TypeScale.heading)
            .pageRows()
            .listRowSeparator(.hidden, edges: .bottom)
            .alert(problem?.title ?? "", isPresented: .constant(problem != nil), presenting: problem) { _ in
                Button("OK") { lock.dismissProblem() }
            } message: { problem in
                Text(problem.message)
            }
            Text(
                "Asks for your face, fingerprint or device passcode when you come back. "
                    + "The app switcher does not show what is in the app."
            )
            .font(TypeScale.detail)
            .foregroundStyle(Palette.muted)
            .pageRows()
            .listRowSeparator(.hidden)
        }
    }
}
