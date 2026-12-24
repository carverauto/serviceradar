import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

/// What kind of device it is, with a sign for its state.
struct DeviceGlyph: View {
    let type: String?
    let standing: DeviceStanding
    let hasSign: Bool

    var body: some View {
        Image(systemName: symbol)
            .symbolVariant(.none)
            .environment(\.symbolVariants, .none)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(Palette.ink)
            .frame(width: 28, height: 28)
            .overlay(alignment: .bottomTrailing) {
                if hasSign {
                    Image(systemName: sign.symbol)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Palette.canvas, sign.color)
                        .background(Palette.canvas, in: .circle.inset(by: -1.5))
                        .offset(x: 8, y: 8)
                }
            }
            .accessibilityHidden(true)
    }

    private var sign: (symbol: String, color: Color) {
        switch standing {
        case .offline: ("xmark.circle.fill", Status.critical.fill)
        case .unknown: ("questionmark.circle.fill", Palette.outline)
        case .online: ("checkmark.circle.fill", Palette.outline)
        }
    }

    private var symbol: String {
        let type = type?.lowercased() ?? ""
        return Self.symbols.first { type.contains($0.word) }?.symbol ?? "network"
    }

    /// The first word that is part of the type counts.
    private static let symbols: [(word: String, symbol: String)] = [
        ("switch", "arrow.left.arrow.right"), ("router", "arrow.up.and.down.and.arrow.left.and.right"),
        ("firewall", "shield"), ("access point", "wifi"), ("wireless", "wifi"), ("wi-fi", "wifi"),
        ("controller", "slider.horizontal.below.rectangle"), ("ups", "minus.plus.batteryblock"),
        ("power", "powerplug"), ("camera", "video"), ("printer", "printer"), ("storage", "externaldrive"),
        ("nas", "externaldrive"), ("server", "server.rack"), ("host", "server.rack"), ("hypervisor", "server.rack"),
        ("phone", "phone"), ("laptop", "laptopcomputer"), ("desktop", "desktopcomputer"),
        ("workstation", "desktopcomputer"), ("tablet", "ipad"), ("clock", "clock"), ("sensor", "sensor"),
        ("meter", "gauge.with.dots.needle.33percent"), ("reader", "lock.rectangle"), ("badge", "lock.rectangle"),
    ]
}

/// The sign for the state of a device or of a port.
struct StandingSign: View {
    private let symbol: String
    private let color: Color
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 17

    init(standing: DeviceStanding) {
        switch standing {
        case .offline: self.init("xmark.circle.fill", Status.critical.fill)
        case .unknown: self.init("questionmark.circle", Palette.muted)
        case .online: self.init("checkmark.circle.fill", Palette.outline)
        }
    }

    init(_ port: PortStanding) {
        switch port {
        case .down: self.init(standing: .offline)
        case .up, .errors: self.init(standing: .online)
        case .unknown: self.init(standing: .unknown)
        case .noLink, .off: self.init("minus.circle", Palette.muted)
        }
    }

    private init(_ symbol: String, _ color: Color) {
        self.symbol = symbol
        self.color = color
    }

    var body: some View {
        Image(systemName: symbol).font(.system(size: min(size, 40), weight: .semibold)).foregroundStyle(color)
            .accessibilityHidden(true)
    }
}
