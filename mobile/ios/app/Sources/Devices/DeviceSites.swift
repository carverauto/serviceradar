import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The sites with a tick for each device. A tap shows only the devices of one of them.
struct DeviceSites: View {
    let screen: DevicesScreen
    let tally: DeviceTally
    let formats: Formats
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        if let site = tally.sites.first(where: { $0.site != nil && $0.site == screen.site }) {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    screen.choose(site: nil)
                } label: {
                    Label("All sites", systemImage: "chevron.backward")
                        .font(TypeScale.label)
                        .foregroundStyle(Palette.brand)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                SiteRow(site: site, most: most([site]), formats: formats)
            }
            .padding(.horizontal, side)
        } else if !tally.sites.isEmpty {
            all
        }
    }

    private var all: some View {
        let shown = screen.showsAllSites ? tally.sites : tally.firstSites
        let (trouble, calm) = (shown.filter(\.hasTrouble), shown.filter { !$0.hasTrouble })
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(trouble) { button($0, most: most(trouble), isSmall: false) }
            let columns = textSize.isAccessibilitySize ? 1 : 2
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 22), count: columns), alignment: .leading,
                spacing: 0
            ) {
                ForEach(calm) { button($0, most: most(calm), isSmall: true) }
            }
            if let more = tally.moreSites(formats) {
                Button(screen.showsAllSites ? "Fewer sites" : more) { screen.showsAllSites.toggle() }
                    .font(TypeScale.label)
                    .foregroundStyle(Palette.brand)
                    .frame(minHeight: 44)
            }
        }
        .padding(.horizontal, side)
    }

    /// The devices of the largest site that has a tick for each one.
    private func most(_ sites: [SiteCount]) -> Int {
        sites.map(\.counts.all).filter { $0 <= SiteBar.mostTicks }.max() ?? SiteBar.mostTicks
    }

    @ViewBuilder private func button(_ site: SiteCount, most: Int, isSmall: Bool) -> some View {
        let row = SiteRow(site: site, most: most, isSmall: isSmall, formats: formats)
        // No query finds the devices without a site.
        if site.site == nil {
            row
        } else {
            Button {
                screen.choose(site: site.site)
            } label: {
                row.contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }
}

private struct SiteRow: View {
    let site: SiteCount
    let most: Int
    var isSmall = false
    let formats: Formats
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let counts = site.counts
        // With the largest text a site without trouble has one line.
        let isShort = textSize.isAccessibilitySize && isSmall
        VStack(alignment: .leading, spacing: isSmall ? 6 : 5) {
            let layout =
                textSize.isAccessibilitySize && !isShort
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Spacing.small))
            layout {
                NameText(site.name).font(isSmall ? TypeScale.detail : TypeScale.label)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(site.text(formats))
                    .font(isSmall ? TypeScale.detail.monospacedDigit() : TypeScale.label)
                    .foregroundStyle(
                        counts.offline > 0
                            ? Status.critical.foreground : counts.unknown > 0 ? Palette.ink : Palette.muted
                    )
                    .layoutPriority(1)
            }
            if !isShort {
                SiteTicks(
                    SiteBar(
                        offline: counts.offline, unknown: counts.unknown,
                        online: max(0, counts.all - counts.offline - counts.unknown)), most: most, isQuiet: isSmall)
            }
        }
        .foregroundStyle(Palette.ink)
        .padding(.vertical, 5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(site.name), \(site.text(formats))")
    }
}
