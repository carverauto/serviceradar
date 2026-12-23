import ServiceRadarAppModel
import SwiftUI
import UIKit

@main struct ServiceRadarApp: App {
    @State private var model: AppModel
    @State private var cover: LockCover
    @State private var network: NetworkWatch

    init() {
        let media = DeviceMedia()
        let model = AppModel(
            storage: DeviceStorage(), transport: URLSessionTransport(), browser: SystemBrowser(),
            digest: CryptoKitDigest(), deviceName: UIDevice.current.name, media: media.cameraMedia, lock: .ofDevice())
        media.model = model
        _model = State(initialValue: model)
        _cover = State(initialValue: LockCover(model: model))
        _network = State(initialValue: NetworkWatch(model: model))
    }

    var body: some Scene {
        WindowGroup {
            LockedRootView(model: model)
        }
    }
}
