import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The measures of a device over time, one at a time, with the value at a moment that a finger chooses.
struct DeviceMeasures: View {
    let screen: DeviceScreen
    let page: DevicePage
    let context: RowContext
    let place: Place
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        PartSection("Measures", page.measures, place, retry: screen.retry) { measures in
            if let view = screen.measureView(context) {
                if measures.count > 1 {
                    SegmentChoice(
                        "Measures", measures.map { ($0, shortTitle($0)) },
                        chosen: Binding(get: { view.measure }, set: { screen.choose($0) })
                    )
                    .padding(.horizontal, side)
                    .padding(.top, Spacing.large)
                    .padding(.bottom, Spacing.medium)
                } else {
                    SectionHeader(view.measure.title)
                }
                drawing(view)
            }
        }
    }

    /// The control has room for one word each.
    private func shortTitle(_ measure: DeviceMeasure) -> String {
        measure.title.replacingOccurrences(of: " (average)", with: "")
    }

    @ViewBuilder private func drawing(_ view: MeasureView) -> some View {
        let layout =
            textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .bottom, spacing: Spacing.medium))
        layout {
            VStack(alignment: .leading, spacing: 2) {
                if view.measure.title.contains("average") {
                    Text("Average of all").font(TypeScale.detail).foregroundStyle(Palette.muted)
                }
                Text(value(view)).narrow(.bandTitle).monospacedDigit()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: textSize.isAccessibilitySize ? .leading : .trailing, spacing: 0) {
                if let at = screen.moment ?? view.sample?.at {
                    Text("at \(context.point(at))").font(TypeScale.detail.monospacedDigit())
                        .foregroundStyle(Palette.muted)
                }
                ranges(view.range)
            }
        }
        .padding(.horizontal, side)
        if let failure = view.failure {
            VStack(alignment: .leading, spacing: Spacing.small) {
                Problem(text: failure.message(for: place.name), retry: screen.retry)
            }
            .padding(.horizontal, side)
            .padding(.vertical, Spacing.small)
        }
        if let chart = view.chart {
            MeasureChart(
                chart, sample: view.sample, moment: screen.moment,
                sentence: "\(view.measure.title), last \(view.range.words)", value: view.measure.text,
                time: { context.point($0) }, choose: { screen.choose(moment: $0) }
            )
            // Larger words would hide the line.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        } else if view.isLoading {
            ProgressView().accessibilityLabel("Loading").frame(maxWidth: .infinity, minHeight: 180)
        }
    }

    private func value(_ view: MeasureView) -> String {
        view.message ?? view.sample?.value.map(view.measure.text) ?? " "
    }

    private func ranges(_ range: TimeRange) -> some View {
        Menu {
            Picker("Time", selection: Binding(get: { range }, set: { screen.choose($0) })) {
                ForEach(TimeRange.allCases, id: \.self) { Text($0.words).tag($0) }
            }
        } label: {
            HStack(spacing: 5) {
                Text(range.words)
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
            }
            .font(TypeScale.label)
            .foregroundStyle(Palette.brand)
            .frame(minHeight: 32)
            .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel("Time: \(range.words)")
    }
}
