import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarUI
import SwiftUI

struct Top: View {
    let ground: BrandMark.Ground

    var body: some View {
        HStack(spacing: 10) {
            BrandMark(ground)
            Text("noc.example.com").font(TypeScale.label)
            Spacer()
            Button("Search", systemImage: "magnifyingglass") {}
            Button("Account and settings", systemImage: "person") {}
        }
        .buttonStyle(RoundStyle())
        .padding(.horizontal, Spacing.side)
    }
}

struct HomePart: View {
    let state: FieldState
    var onAcknowledge: () -> Void = {}

    var body: some View {
        StateField(state) {
            Top(ground: state == .critical ? .field : .tile)
            Verdict(
                "12 devices are offline at Harbor West",
                detail: state == .critical
                    ? "Since 02:14, for 17 min. Not acknowledged." : "For 18 min. You acknowledged it at 02:32."
            ).padding(.top, 14)
            if let order = FailureOrder(Samples.failure, now: Samples.now) {
                FailureOrderView(order, time: Samples.time).padding(.vertical, 20)
            }
            ButtonRow {
                Button("Acknowledge", action: onAcknowledge).buttonStyle(PillStyle(.answer, fills: true))
                Button("Open") {}.buttonStyle(PillStyle(.second))
            }.padding(.horizontal, Spacing.side)
        }
    }
}

/// A second after it opens, the red runs out as after Acknowledge.
struct TakenPage: View {
    @State private var state = FieldState.critical

    var body: some View {
        ScrollView {
            HomePart(state: state) { state = .criticalEdge }
            EventsPart()
        }
        .overlay(alignment: .bottom) { Button("Red again") { state = .critical } }
        .task {
            try? await Task.sleep(for: .seconds(1))
            state = .criticalEdge
        }
    }
}

struct SitesPart: View {
    var body: some View {
        StateField(.critical) {
            Top(ground: .field)
            Verdict("71 devices are offline at 3 sites", detail: "First Harbor West, at 02:09. None is acknowledged.")
                .padding(.top, 14)
            SiteOrderView(Samples.sites, now: Samples.now, time: Samples.time).padding(.vertical, 20)
            ButtonRow {
                Button("Acknowledge all 3") {}.buttonStyle(PillStyle(.answer, fills: true, isBusy: true))
                Button("Open") {}.buttonStyle(PillStyle(.second))
            }.padding(.horizontal, Spacing.side)
        }
    }
}

struct CalmPart: View {
    var body: some View {
        StateField(.calm) {
            Top(ground: .field)
            Verdict("All 214 devices are online", detail: "No open alerts. Last change at 01:10, at Mill Street.")
                .padding(.top, 14)
            DayLanesView(Samples.day, zone: Samples.zone, time: Samples.time).padding(.top, 26)
        }
        SectionHeader("Last 24 hours") { Button("Edit") {} }
        DayLanesView(Samples.oneDay, zone: Samples.zone, time: Samples.time)
        SectionHeader("On the canvas")
        DayLanesView(Samples.day, zone: Samples.zone, time: Samples.time)
    }
}

struct TypesPart: View {
    var body: some View {
        StateField(.criticalEdge) {
            Top(ground: .tile)
            Verdict("251 devices are offline at Harbor West", detail: "For 21 min. Kim Lee has it.").padding(.top, 14)
            if let order = FailureOrder(Samples.largeFailure, now: Samples.now) {
                FailureOrderView(order, time: Samples.time).padding(.top, 20)
            }
        }
        SectionHeader("Sites on the canvas")
        SiteOrderView(Samples.sites, now: Samples.now, time: Samples.time)
    }
}

struct SmallPart: View {
    let state: FieldState

    var body: some View {
        StateField(state) {
            Top(ground: .tile)
            Verdict("ap-lobby-03 is offline at Mill Street", detail: "For 40 min. Not acknowledged.", size: .small)
                .padding(.top, 14)
            if let order = FailureOrder(
                [
                    FailedGroup(
                        name: "mill-street-lobby-access-point-03", steps: [.init(at: Samples.at(25, 51), count: 1)])
                ],
                now: Samples.now)
            {
                FailureOrderView(order, time: Samples.time).padding(.top, 20)
            }
        }
        EventsPart()
    }
}

struct EventsPart: View {
    var body: some View {
        SectionHeader("Last 12 hours")
        EventList(
            [
                EventItem(
                    id: "1", time: "02:32", title: "You acknowledged Harbor West",
                    detail: "18 min after the outage began",
                    mark: .action),
                EventItem(
                    id: "2", time: "02:26", title: "wan-2 at Mill Street is at 91%", detail: "Above 85% for 5 min",
                    mark: .open(.warning), sign: .warning),
                EventItem(
                    id: "3", time: "02:14", title: "12 devices offline at Harbor West",
                    detail: "core-sw-01 and ups-02 first", mark: .open(.critical), sign: .critical),
                EventItem(
                    id: "4", time: "01:52", title: "ups-02 is on battery",
                    detail: "Harbor West, 22 min before the outage, with a second line that needs more room",
                    mark: .open(.warning), sign: .warning),
                EventItem(
                    id: "5", time: "00:52", title: "4 devices were offline at Mill Street", detail: "For 18 min",
                    mark: .over(1080)),
                EventItem(
                    id: "6", time: "23:05", title: "db-02 disk is 88% full", detail: "Old Town, limit 85%",
                    mark: .open(.warning), sign: .warning),
            ], onOpen: { _ in })
    }
}
