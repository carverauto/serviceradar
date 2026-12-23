import ServiceRadarCameras
import ServiceRadarDesign
import SwiftUI

/// The day before and after, and any other up to today.
struct DayChoice: View {
    let day: RecordingDay
    let open: (RecordingDay) -> Void
    @State private var isOpen = false
    private var reading = Reading()

    init(day: RecordingDay, open: @escaping (RecordingDay) -> Void) {
        self.day = day
        self.open = open
    }

    var body: some View {
        HStack(spacing: 0) {
            button("Previous day", "chevron.backward", to: day.previous)
            Button {
                isOpen = true
            } label: {
                Text(name).frame(minHeight: 44).contentShape(.rect)
            }
            .accessibilityLabel("Day: \(name)")
            button("Next day", "chevron.forward", to: day.next, isPossible: day.time.upperBound <= Date())
        }
        .padding(.trailing, -12)
        .sheet(isPresented: $isOpen) { DaySheet(day: day, isOpen: $isOpen, open: open) }
    }

    private var name: String {
        let name = reading.day(day.time.lowerBound)
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    private func button(
        _ name: String, _ symbol: String, to day: RecordingDay, isPossible: Bool = true
    ) -> some View {
        Button {
            open(day)
        } label: {
            Label(name, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(width: 38, height: 44)
                .contentShape(.rect)
        }
        .foregroundStyle(isPossible ? Palette.brand : Palette.outline)
        .disabled(!isPossible)
    }
}

private struct DaySheet: View {
    let day: RecordingDay
    @Binding var isOpen: Bool
    let open: (RecordingDay) -> Void

    var body: some View {
        NavigationStack {
            DatePicker(
                "Day",
                selection: Binding(
                    get: { day.time.lowerBound },
                    set: {
                        isOpen = false
                        open(RecordingDay(containing: $0, zone: .current))
                    }), in: ...Date(), displayedComponents: .date
            )
            .datePickerStyle(.graphical)
            .labelsHidden()
            .padding(.horizontal, Spacing.medium)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Palette.canvas)
            .navigationTitle("Day")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { isOpen = false } } }
        }
        .foregroundStyle(Palette.ink)
        .tint(Palette.brand)
        .presentationDetents([.height(480), .large])
    }
}

/// Goes to a time of the open day to the minute, which a finger on the timeline cannot do.
struct TimeChoice: View {
    let day: RecordingDay
    /// What the wheels start with.
    let time: Date
    let jump: (Date) -> Void
    @State private var chosen = Date()
    @State private var isOpen = false

    var body: some View {
        Button {
            chosen = time
            isOpen = true
        } label: {
            Text("Go to time").font(TypeScale.label).frame(minHeight: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.vertical, -12)
        .foregroundStyle(Palette.brand)
        .sheet(isPresented: $isOpen) {
            NavigationStack {
                DatePicker("Go to time", selection: $chosen, displayedComponents: .hourAndMinute)
                    .environment(\.timeZone, day.zone)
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
        // The wheels have no day. The one of their time can be another one.
        let clock = day.clock(at: chosen)
        jump(day.time(hour: clock.hour, minute: clock.minute, near: time))
    }
}
