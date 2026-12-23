import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// How much of the last days it answered. A tap opens all times.
struct UptimeSection: View {
    let uptime: DeviceUptime
    let context: RowContext
    @State private var isOpen = false

    var body: some View {
        SectionHeader(uptime.title) {
            Button("All times") { isOpen = true }.frame(minWidth: 44, minHeight: 44, alignment: .trailing)
        }
        if let detail = uptime.detail {
            Text(detail).font(TypeScale.detail).foregroundStyle(Palette.muted).pageSidePadding().padding(.bottom, 10)
        }
        UptimeView(uptime.strip) { context.point($0) }
            .contentShape(.rect)
            .onTapGesture { isOpen = true }
            .sheet(isPresented: $isOpen) {
                SheetView { UptimeTimes(uptime: uptime, context: context) }.pageSides()
                    .presentationDetents([.medium, .large])
            }
    }
}

/// Every change, with now on top.
private struct UptimeTimes: View {
    let uptime: DeviceUptime
    let context: RowContext

    var body: some View {
        List {
            ForEach(Array(uptime.spans.reversed().enumerated()), id: \.offset) { index, span in
                HStack(spacing: 12) {
                    StandingSign(standing: span.standing)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(span.standing.rawValue) for \(durationText(span.length))").font(TypeScale.heading)
                        Text("\(context.moment(span.from)) to \(index == 0 ? "now" : context.moment(span.to))")
                            .font(TypeScale.detail)
                            .foregroundStyle(Palette.muted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
            .pageRows()
        }
        .screenBackground()
        .navigationTitle("Last 7 days")
        .navigationBarTitleDisplayMode(.inline)
    }
}
