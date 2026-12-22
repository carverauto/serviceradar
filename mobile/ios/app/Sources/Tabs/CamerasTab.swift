import ServiceRadarAppModel
import SwiftUI

struct CamerasTab: View {
    let access: Access

    var body: some View {
        AreaPlaceholder(symbol: "video", title: "Cameras", access: access)
    }
}
