import ServiceRadarCameras
import ServiceRadarDesign
import SwiftUI

/// The day before and after, and any other up to today.
struct DayChoice: View {
    let day: RecordingDay
    let open: @MainActor (RecordingDay) -> Void

    var body: some View {
        HStack(spacing: Spacing.medium) {
            button("Previous day", "chevron.backward", to: day.previous)
            DatePicker(
                "Day",
                selection: Binding(
                    get: { day.time.lowerBound }, set: { open(RecordingDay(containing: $0, zone: .current)) }),
                in: ...Date(), displayedComponents: .date
            )
            .labelsHidden()
            button("Next day", "chevron.forward", to: day.next, isPossible: day.time.upperBound <= Date())
        }
        .frame(maxWidth: .infinity)
    }

    private func button(
        _ name: String, _ symbol: String, to day: RecordingDay, isPossible: Bool = true
    ) -> some View {
        Button {
            open(day)
        } label: {
            Label(name, systemImage: symbol)
                .labelStyle(.iconOnly)
                .font(TypeScale.heading)
                .padding(Spacing.small)
                .contentShape(Rectangle())
        }
        .foregroundStyle(isPossible ? Palette.brand : Palette.muted)
        .disabled(!isPossible)
    }
}

/// Goes to a time to the minute, which a finger on the timeline cannot do.
struct TimeChoice: View {
    /// What the wheels start with.
    let time: Date
    let jump: (Date) -> Void
    @State private var chosen = Date()
    @State private var isOpen = false

    var body: some View {
        Button("Go to time") {
            chosen = time
            isOpen = true
        }
        .foregroundStyle(Palette.brand)
        .sheet(isPresented: $isOpen) {
            NavigationStack {
                DatePicker("Go to time", selection: $chosen, displayedComponents: .hourAndMinute)
                    .datePickerStyle(.wheel)
                    .labelsHidden()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Palette.canvas)
                    .navigationTitle("Go to time")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { isOpen = false } }
                        ToolbarItem(placement: .confirmationAction) { Button("OK") { go() } }
                    }
            }
            .foregroundStyle(Palette.ink)
            .tint(Palette.brand)
            .presentationDetents([.medium])
        }
    }

    private func go() {
        isOpen = false
        // The wheels keep the seconds of the time they started with.
        jump(Calendar.current.dateInterval(of: .minute, for: chosen)?.start ?? chosen)
    }
}
