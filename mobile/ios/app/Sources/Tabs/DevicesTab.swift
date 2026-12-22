import ServiceRadarAppModel
import SwiftUI

struct DevicesTab: View {
    let access: Access

    var body: some View {
        AreaPlaceholder(symbol: "server.rack", title: "Devices", access: access)
    }
}
