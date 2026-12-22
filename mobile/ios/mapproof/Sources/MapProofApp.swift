import ServiceRadarCore
import ServiceRadarMap
import SwiftUI

/// Shows that a phone draws the largest map a dashboard may have. See mobile/README.md.
@main struct MapProofApp: App {
    var body: some Scene {
        WindowGroup {
            ProofView()
        }
    }
}

private struct ProofView: View {
    @State private var seed: UInt64 = 1
    @State private var layers = proofLayers(seed: 1)
    @State private var isDark = false
    @State private var tapped = "Tap a point"

    var body: some View {
        VStack {
            LayerMap(layers: layers, camera: nil, palette: isDark ? .dark : .light, tiles: nil) { source, row in
                if case .string(let name) = source.rows.value("name", row) { tapped = "\(source.layer.id): \(name)" }
            }
            Text(tapped)
            HStack {
                Button("Light or dark") { isDark.toggle() }
                Button("New rows") {
                    seed += 1
                    layers = proofLayers(seed: seed)
                }
            }
        }
    }
}
