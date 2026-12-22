import MapLibre

/// The pictures of a background map that MapLibre keeps on this device for all installations. They and their
/// addresses tell where an installation is.
@MainActor public func deleteMapTiles() {
    MLNOfflineStorage.shared.clearAmbientCache { _ in }
}
