import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarUI
import SwiftUI

/// The drawings of the pages of devices.
struct DevicesPart: View {
    @State private var moment: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader("Sites")
            VStack(alignment: .leading, spacing: 14) {
                SiteTicks(SiteBar(offline: 12, unknown: 0, online: 19), most: 40)
                SiteTicks(SiteBar(offline: 0, unknown: 2, online: 38), most: 40)
                SiteTicks(SiteBar(offline: 0, unknown: 0, online: 24), most: 40, isQuiet: true)
                SiteTicks(SiteBar(offline: 312, unknown: 40, online: 1588), most: 40)
            }
            .padding(.horizontal, Spacing.side)
            SectionHeader("Availability")
            UptimeView(Samples.uptime, time: Samples.time)
            SectionHeader("Last reply at 02:14")
            if let replies = Samples.replies { RepliesChart(replies, value: Self.milliseconds, time: Samples.time) }
            SectionHeader("Battery")
            if let chart = Samples.charge {
                MeasureChart(
                    chart, sample: nil, moment: moment, sentence: "Battery, last 40 minutes",
                    value: { "\(Int($0))%" }, time: Samples.time, axis: Samples.time, choose: { moment = $0 })
            }
            SectionHeader("Ports")
            PortFaceView(Samples.ports, sentence: "Every kind of port")
            VStack(spacing: 14) { ForEach([0, 0.02, 0.4, 0.93], id: \.self) { LoadBar($0) } }
                .padding(Spacing.side)
        }
    }

    private static func milliseconds(_ value: Double) -> String { "\(Int(value)) ms" }
}
