import ServiceRadarAppModel
import SwiftUI

struct DashboardsTab: View {
    let access: Access

    var body: some View {
        AreaPlaceholder(symbol: "square.grid.2x2", title: "Dashboards", access: access)
    }
}
