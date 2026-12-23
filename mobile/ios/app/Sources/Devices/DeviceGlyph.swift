import ServiceRadarDesign
import ServiceRadarExplore
import SwiftUI

/// What kind of device it is. A sign on it says that it is offline or that nobody knows.
struct DeviceGlyph: View {
    let type: String?
    let standing: DeviceStanding

    var body: some View {
        Image(systemName: symbol)
            .symbolVariant(.none)
            .environment(\.symbolVariants, .none)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(Palette.ink)
            .frame(width: 28, height: 28)
            .overlay(alignment: .bottomTrailing) {
                if let sign {
                    Image(systemName: sign.symbol)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Palette.canvas, sign.color)
                        .background(Palette.canvas, in: .circle.inset(by: -1.5))
                        .offset(x: 8, y: 8)
                }
            }
            .accessibilityHidden(true)
    }

    private var sign: (symbol: String, color: Color)? {
        switch standing {
        case .offline: ("xmark.circle.fill", Status.critical.fill)
        case .unknown: ("questionmark.circle.fill", Palette.outline)
        case .online: nil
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

/// The word and the sign for the state of a device.
struct StandingSign: View {
    let standing: DeviceStanding
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 17

    init(standing: DeviceStanding) { self.standing = standing }

    var body: some View {
        Image(systemName: symbol).font(.system(size: min(size, 40), weight: .semibold)).foregroundStyle(color)
            .accessibilityHidden(true)
    }

    private var symbol: String {
        switch standing {
        case .offline: "xmark.circle.fill"
        case .unknown: "questionmark.circle"
        case .online: "checkmark.circle.fill"
        }
    }

    private var color: Color {
        switch standing {
        case .offline: Status.critical.fill
        case .unknown: Palette.muted
        case .online: Palette.outline
        }
    }
}
