import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarUI
import SwiftUI

struct AlertPage: View {
    var body: some View {
        ScrollView {
            StateField(.critical) {
                AlertHeadline(
                    "core-sw-01 is offline",
                    detail: "Critical, at Harbor West, for 17 min. Escalated at 02:20, not acknowledged.",
                    sign: .critical
                ).padding(.top, Spacing.medium)
            }
            if let score = Samples.score {
                TimeScoreView(score, zone: Samples.zone, time: Samples.time).padding(.top, Spacing.medium)
            }
            EventsPart()
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            AnswerBar(.open) { _ in
            } menu: {
                Button("Resolve") {}
            }
        }
    }
}

struct LimitPart: View {
    var body: some View {
        StateField(.warningEdge) {
            AlertHeadline(
                "db-02 disk is 88% full", detail: "Warning, at Old Town. You acknowledged it at 23:05.", sign: .warning
            ).padding(.top, Spacing.medium)
        }
        if let disk = LimitDrawing(Samples.disk, limit: Limit(85), now: Samples.now) {
            LimitChart(disk, value: { "\(Int($0.rounded()))%" }, time: Samples.time)
        }
        SectionHeader("Below the limit, with a gap")
        if let battery = LimitDrawing(Samples.battery, limit: Limit(20, .below), now: Samples.now) {
            LimitChart(battery, value: { "\(Int($0.rounded()))%" }, time: Samples.time)
        }
        SectionHeader("No limit")
        if let link = LimitDrawing(Samples.link, limit: nil, now: Samples.now) {
            LimitChart(link, value: { "\(Int($0.rounded())) Mbit/s" }, time: Samples.time)
        }
    }
}

struct AlertsPart: View {
    private let hour = TimeWindow(start: Samples.at(25, 31), now: Samples.now)

    var body: some View {
        AlertBand("core-sw-01 is offline", detail: "Harbor West, with 11 more devices, for 17 min") {
            AnswerStrip([.init(from: Samples.at(26, 14), to: nil)], in: hour).padding(.leading, Spacing.side)
        } actions: {
            Button("Acknowledge") {}.buttonStyle(PillStyle(.answer, fills: true))
            Button("Open") {}.buttonStyle(PillStyle(.second))
        }
        SectionHeader("Also not acknowledged")
        AlertRow(.warning, title: "wan-2 at Mill Street is at 91%", detail: "Limit 85%", age: "5 min") {
            SmallLine(Samples.link, limit: Limit(85))
        }
        AlertRow(.critical, title: "cam-gate-2 is offline", detail: "Old Town", age: "39 min") {
            AnswerStrip(
                [
                    .init(from: Samples.at(25, 36), to: Samples.at(25, 44), isUnknown: true),
                    .init(from: Samples.at(25, 52), to: nil),
                ], in: hour
            ).frame(width: 84)
        }
        AlertRow(.snoozed, title: "label-svc answers in 900 ms", detail: "Until 08:00", age: "48 min")
        AlertRow(.resolved, title: "ap-lobby-03 is online again", detail: "Mill Street", age: "01:10")
        AlertRow(.info, title: "New device core-sw-02", detail: "Harbor West", age: "3 h")
    }
}

struct BarsPart: View {
    var body: some View {
        VStack(spacing: Spacing.medium) {
            AlertBar("12 offline at Harbor West", detail: "17 min, not acknowledged", onOpen: {}, onAcknowledge: {})
                .padding(.horizontal, 21)
            AlertBar(
                "12 offline at Harbor West", detail: "17 min, not acknowledged", isBusy: true, onOpen: {},
                onAcknowledge: {}
            ).padding(.horizontal, 21)
            UndoStrip(alerts: 3, seconds: 4) {}.padding(.horizontal, 21)
            AnswerBar(.open) { _ in
            } menu: {
                Button("Resolve") {}
            }
            AnswerBar(.open, busy: .acknowledge) { _ in
            } menu: {
                Button("Resolve") {}
            }
            AnswerBar(.acknowledged) { _ in
            } menu: {
                Button("Copy link") {}
            }
            AnswerBar(.snoozed, isEnabled: false) { _ in
            } menu: {
                Button("Copy link") {}
            }
        }
    }
}

struct ButtonsPart: View {
    var body: some View {
        VStack(spacing: Spacing.medium) {
            buttons.padding(Spacing.side)
            buttons.padding(Spacing.side).environment(\.tone, .critical).background(Palette.Field.critical)
            buttons.padding(Spacing.side).environment(\.tone, .calm).background(Palette.Field.calm)
        }
    }

    private var buttons: some View {
        VStack(spacing: Spacing.betweenButtons) {
            Button("Connect") {}.buttonStyle(PillStyle(.main, fills: true))
            ButtonRow {
                Button("Acknowledge") {}.buttonStyle(PillStyle(.answer, fills: true))
                Button("Open") {}.buttonStyle(PillStyle(.second))
                Button("More", systemImage: "ellipsis") {}.buttonStyle(RoundStyle(size: 54))
            }
            ButtonRow {
                Button("Connecting") {}.buttonStyle(PillStyle(.main, fills: true, isBusy: true))
                Button("Off") {}.buttonStyle(PillStyle(.main)).disabled(true)
            }
        }
    }
}

struct MarkPart: View {
    @State private var turn = Angle.zero

    var body: some View {
        VStack(spacing: Spacing.large) {
            BrandMark(.tile, size: 200)
            BrandMark(.field, size: 200, turn: turn).padding(Spacing.large).background(Palette.Field.calm)
            Button("Turn") { withAnimation(.easeInOut(duration: 1.4)) { turn += .degrees(360) } }
        }.frame(maxHeight: .infinity)
    }
}
