import ServiceRadarAppModel
import ServiceRadarDashboards
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The ports on the page of a device: a drawing of them, those that carry most, and what is wrong. A few are only rows.
struct PortsSection: View {
    let ports: DevicePorts
    let screen: DeviceScreen
    let formats: Formats
    let place: Place
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let title = ports.isFew ? ports.ports.count == 1 ? "Port" : "Ports" : ports.title
        SectionHeader(title) {
            if let age = ports.age { Text(age).foregroundStyle(Palette.muted) }
        }
        if ports.isFew {
            rows
            problem
        } else {
            // With the largest text the drawing would say the same words again.
            if !ports.drawn.isEmpty, !textSize.isAccessibilitySize {
                PortFaceView(ports.drawn.map { ($0.number, $0.mark) }, sentence: title)
            }
            if !ports.onPage.isEmpty {
                Text("Busiest now").font(TypeScale.label).foregroundStyle(Palette.muted)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, side)
                    .padding(.top, Spacing.medium)
                rows
            }
            if let faults = ports.faults {
                PortFaultsRow(text: faults, isDown: ports.choiceOfFaults == .down) { openAll(ports.choiceOfFaults) }
            }
            problem
            allPorts
        }
    }

    private var rows: some View {
        ForEach(ports.onPage) { port in
            PortRow(port: port) { place.screens.openInterface(port.row, of: screen, in: place.tab) }
        }
    }

    @ViewBuilder private var problem: some View {
        if let note = screen.portsNote {
            VStack(alignment: .leading, spacing: Spacing.small) { Problem(text: note, retry: screen.retry) }
                .padding(.horizontal, side)
                .padding(.top, Spacing.small)
        }
    }

    private var allPorts: some View {
        Button {
            openAll(ports.firstChoice)
        } label: {
            HStack(spacing: 6) {
                Text(ports.isCut ? "All ports" : "All \(formats.count(ports.ports.count)) ports")
                Image(systemName: "chevron.forward").font(.system(size: 12, weight: .semibold))
                    .accessibilityHidden(true)
            }
            .font(TypeScale.label)
            .foregroundStyle(Palette.brand)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, side)
        .padding(.top, 4)
    }

    private func openAll(_ choice: PortChoice) { place.screens.openPorts(of: screen, on: choice, in: place.tab) }
}

/// What is wrong with the ports, in one row.
private struct PortFaultsRow: View {
    let text: String
    let isDown: Bool
    let open: () -> Void
    @Environment(\.pageSide) private var side

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                Image(systemName: isDown ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 19))
                    .foregroundStyle(isDown ? Status.critical.fill : Status.warning.fill)
                    .frame(width: 26)
                    .accessibilityHidden(true)
                Text(text).font(TypeScale.heading).foregroundStyle(Palette.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward").foregroundStyle(Palette.muted).accessibilityHidden(true)
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 8)
            .padding(.horizontal, side)
            .frame(minHeight: 56)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}

extension DevicePort {
    fileprivate var mark: PortFace.Mark {
        switch standing {
        case .down: .down
        case .errors: .errors(load)
        case .up: .used(load)
        case .noLink, .off: .free
        case .unknown: .unknown
        }
    }
}
