import ServiceRadarAppModel
import ServiceRadarDesign
import ServiceRadarDrawing
import ServiceRadarExplore
import ServiceRadarUI
import SwiftUI

/// The ports on the page of a device: a drawing of them, and those with a fault.
struct PortsSection: View {
    let ports: DevicePorts
    let note: String?
    let screen: DeviceScreen
    let context: RowContext
    let place: Place
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        if ports.ports.count <= DevicePage.fewPorts, !ports.isCut { rows } else { drawing }
    }

    @ViewBuilder private var rows: some View {
        SectionHeader(ports.ports.count == 1 ? "Port" : "Ports") {
            if let age = ports.age { Text(age).foregroundStyle(Palette.muted) }
        }
        ForEach(ports.groups.flatMap(\.ports)) { port in
            PortRow(port: port, showsNumber: false) {
                place.screens.openInterface(port.row, of: screen.uid, in: place.tab)
            }
        }
        problem
    }

    @ViewBuilder private var problem: some View {
        if let note {
            VStack(alignment: .leading, spacing: Spacing.small) { Problem(text: note, retry: screen.retry) }
                .padding(.horizontal, side)
                .padding(.top, Spacing.small)
        }
    }

    @ViewBuilder private var drawing: some View {
        let title = ports.title
        SectionHeader(title) {
            if let age = ports.age { Text(age).foregroundStyle(Palette.muted) }
        }
        // With the largest text the drawing would say the same words again.
        if !ports.drawn.isEmpty, !textSize.isAccessibilitySize {
            PortFaceView(ports.drawn.map { ($0.number, $0.mark) }, sentence: title)
        }
        ForEach(ports.faults) { port in
            PortFaultRow(port: port) { place.screens.openInterface(port.row, of: screen.uid, in: place.tab) }
        }
        problem
        Button {
            place.screens.openPorts(of: screen, in: place.tab)
        } label: {
            HStack(spacing: 6) {
                Text(ports.isCut ? "All ports" : "All \(context.formats.count(ports.ports.count)) ports")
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
}

private struct PortFaultRow: View {
    let port: DevicePort
    let open: () -> Void
    @Environment(\.pageSide) private var side

    var body: some View {
        let isDown = port.standing == .down
        Button(action: open) {
            HStack(spacing: 14) {
                Image(systemName: isDown ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 19))
                    .foregroundStyle(isDown ? Status.critical.fill : Status.warning.fill)
                    .frame(width: 26)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    NameText(port.name).font(TypeScale.heading)
                    Text([port.standing.rawValue, port.alias].compactMap(\.self).joined(separator: ", "))
                        .font(TypeScale.detail)
                        .foregroundStyle(Palette.muted)
                }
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

/// Which ports carry most now.
struct BusiestPorts: View {
    let ports: [DevicePort]
    let screen: DeviceScreen
    let place: Place

    var body: some View {
        SectionHeader("Busiest ports") { Text("now").foregroundStyle(Palette.muted) }
        ForEach(ports) { port in
            PortRow(port: port, showsNumber: false) {
                place.screens.openInterface(port.row, of: screen.uid, in: place.tab)
            }
        }
    }
}

/// All ports of a device, the faults first.
struct PortsView: View {
    private enum Segment: String, CaseIterable {
        case faults = "Faults"
        case used = "In use"
        case all = "All"
    }

    let screen: PortsScreen
    let place: Place
    @State private var chosen = Segment.all
    @State private var headHeight: CGFloat = 0
    @State private var isHeadGone = false
    @Environment(\.pageSide) private var side
    private var reading = Reading()

    init(screen: PortsScreen, place: Place) {
        self.screen = screen
        self.place = place
    }

    var body: some View {
        let context = reading.context
        let section = screen.device.ports(context)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Text(screen.title(context)).narrow(.pageTitle).lineLimit(1).minimumScaleFactor(0.55)
                    .truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, side)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: {
                        headHeight = $0
                    }
                switch section {
                case .shown(let ports): list(ports, context)
                case .failed(let error):
                    VStack(alignment: .leading, spacing: Spacing.small) {
                        Problem(text: error.message(for: place.name)) { screen.device.retry() }
                    }
                    .padding(side)
                case .none: ProgressView().accessibilityLabel("Loading").frame(maxWidth: .infinity).padding(.top, 60)
                }
            }
            .padding(.bottom, Spacing.large)
        }
        .onScrollGeometryChange(for: Bool.self) { space in
            space.contentOffset.y + space.contentInsets.top > max(1, headHeight)
        } action: {
            isHeadGone = $1
        }
        .background(Palette.canvas)
        .fullWidth()
        .refreshable {
            await screen.device.refresh()
            if !screen.rest.text.isEmpty { await screen.rest.refresh() }
        }
        .whileVisible { await screen.keepFresh(place.access) }
        .navigationTitle(isHeadGone ? screen.title(context) : "")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func list(_ ports: DevicePorts, _ context: RowContext) -> some View {
        Text([ports.title, ports.state].compactMap(\.self).joined(separator: ". "))
            .font(TypeScale.body)
            .foregroundStyle(Palette.muted)
            .padding(.horizontal, side)
            .padding(.top, 4)
        if ports.isCut {
            rest(context)
        } else {
            let segments = Segment.allCases.filter { !groups(ports, $0).isEmpty }
            let segment = segments.contains(chosen) ? chosen : .all
            if segments.count > 1 {
                SegmentChoice(
                    "Ports",
                    segments.map { segment in
                        let count = groups(ports, segment).reduce(0) { $0 + $1.ports.count }
                        return (segment, "\(segment.rawValue) \(context.formats.count(count))")
                    }, chosen: Binding(get: { segment }, set: { chosen = $0 })
                )
                .padding(.horizontal, side)
                .padding(.top, Spacing.medium)
            }
            ForEach(groups(ports, segment)) { group in
                SectionHeader(group.title)
                ForEach(group.ports) { port in
                    PortRow(port: port, showsNumber: true) {
                        place.screens.openInterface(port.row, of: screen.device.uid, in: place.tab)
                    }
                }
            }
        }
    }

    private func groups(_ ports: DevicePorts, _ segment: Segment) -> [DevicePorts.Group] {
        ports.groups.filter { group in
            switch segment {
            case .all: true
            case .faults: group.standing == .down || group.standing == .errors
            case .used: group.standing == .up || group.standing == .errors
            }
        }
    }

    /// A device with more ports than one answer has. They come page by page, in the order of the server.
    @ViewBuilder private func rest(_ context: RowContext) -> some View {
        let contents = screen.restContents(installation: place.name, context)
        let retry: (() -> Void)? = contents.canRetry ? { Task { await screen.rest.retry() } } : nil
        VStack(alignment: .leading, spacing: 0) {
            if contents.isLoading { ProgressView().accessibilityLabel("Loading").frame(maxWidth: .infinity) }
            VStack(alignment: .leading, spacing: Spacing.small) {
                Problem(text: contents.message ?? contents.failure, retry: retry)
            }
        }
        .padding(.horizontal, side)
        .padding(.top, Spacing.medium)
        .task { screen.openRest() }
        ForEach(contents.rows) { row in
            OpenRow(row: row.row) {
                place.screens.openInterface(row.source, of: screen.device.uid, in: place.tab)
            }
            .buttonStyle(.plain)
            .padding(.vertical, 10)
            .padding(.horizontal, side)
        }
        if contents.hasMore { NextPage(list: screen.rest.results) }
    }
}

private struct PortRow: View {
    let port: DevicePort
    let showsNumber: Bool
    let open: () -> Void
    @Environment(\.pageSide) private var side
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        Button(action: open) {
            let layout =
                textSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                if showsNumber, !textSize.isAccessibilitySize {
                    Text(port.number).font(TypeScale.label.monospacedDigit()).frame(width: 30, alignment: .leading)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    NameText(port.name).font(TypeScale.label)
                    if let alias = port.alias {
                        Text(alias).font(TypeScale.caption).foregroundStyle(Palette.muted).lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                end
            }
            .multilineTextAlignment(.leading)
            .foregroundStyle(Palette.ink)
            .padding(.vertical, 7)
            .padding(.horizontal, side)
            .frame(minHeight: 50)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var end: some View {
        switch port.standing {
        case .down: word("Down", "xmark.circle.fill", Status.critical.foreground)
        case .errors, .up:
            if port.standing == .errors {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Status.warning.fill)
                    .accessibilityLabel("Errors")
            }
            if let load = port.load { LoadBar(load).frame(width: 96) }
            if let value = port.value {
                Text(value).font(TypeScale.label.monospacedDigit()).lineLimit(1).fixedSize()
                    .frame(minWidth: port.load == nil ? 0 : 68, alignment: .trailing)
            } else if port.standing == .up {
                word("Up", "checkmark.circle", Palette.muted)
            }
        case .noLink, .off, .unknown:
            Text(port.standing.rawValue).font(TypeScale.detail).foregroundStyle(Palette.muted)
        }
    }

    private func word(_ word: String, _ symbol: String, _ color: Color) -> some View {
        Label(word, systemImage: symbol).font(TypeScale.label).foregroundStyle(color)
    }
}

extension DevicePort {
    /// The number at the end of its name, as it is on the front of the device. Empty for one that is not there.
    fileprivate var number: String {
        guard isPhysical else { return "" }
        let digits = name.reversed().prefix { $0.isASCII && $0.isNumber }
        return digits.isEmpty || digits.count > 4 ? index.map(String.init) ?? "" : String(digits.reversed())
    }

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
