import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// Something measured over time: the value at a moment that a finger chooses, the range, and the chart.
struct OverTime: View {
    let view: MeasureView
    let context: RowContext
    /// The installation's.
    let name: String
    let retry: () -> Void
    let chooseRange: (TimeRange) -> Void
    let chooseMoment: (Date) -> Void
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let layout =
            textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .bottom, spacing: Spacing.medium))
        layout {
            VStack(alignment: .leading, spacing: 2) {
                if view.title.contains("average") {
                    Text("Average of all").font(TypeScale.detail).foregroundStyle(Palette.muted)
                }
                if let value = view.message ?? view.sample?.value.map(view.text) {
                    Text(value).narrow(.bandTitle).monospacedDigit()
                } else if !textSize.isAccessibilitySize {
                    // Keeps the place of the value until it comes.
                    Text(" ").narrow(.bandTitle).accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: textSize.isAccessibilitySize ? .leading : .trailing, spacing: 0) {
                if let time = view.time {
                    Text("at \(time)").font(TypeScale.detail.monospacedDigit())
                        .foregroundStyle(Palette.muted)
                }
                RangeMenu(range: view.range, choose: chooseRange).equatable()
            }
        }
        .padding(.horizontal, side)
        if let failure = view.failure {
            VStack(alignment: .leading, spacing: Spacing.small) {
                Problem(text: failure.message(for: name), retry: retry)
            }
            .padding(.horizontal, side)
            .padding(.vertical, Spacing.small)
        }
        if let chart = view.chart {
            MeasureChart(
                chart, sample: view.sample, moment: view.moment,
                sentence: "\(view.title), last \(view.range.words)", value: view.text,
                time: { context.moment($0) }, axis: { context.point($0) }, choose: chooseMoment
            )
            // Larger words would hide the line.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        } else if view.isLoading {
            ProgressView().accessibilityLabel("Loading").frame(maxWidth: .infinity, minHeight: 180)
        }
    }
}

/// Equal while the range is, so that the page around it can change and an open menu still takes the choice.
private struct RangeMenu: View, Equatable {
    let range: TimeRange
    let choose: (TimeRange) -> Void

    nonisolated static func == (one: Self, other: Self) -> Bool { one.range == other.range }

    var body: some View {
        Menu {
            Picker("Time", selection: Binding(get: { range }, set: { choose($0) })) {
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
