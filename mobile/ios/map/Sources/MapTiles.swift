import MapLibre

/// The pictures of a background map that MapLibre keeps on this device for all installations. They and their
/// addresses tell where an installation is.
@MainActor public func deleteAllMapTiles() async throws {
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
        MLNOfflineStorage.shared.clearAmbientCache { @Sendable error in
            if let error { done.resume(throwing: error) } else { done.resume() }
        }
    }
}
