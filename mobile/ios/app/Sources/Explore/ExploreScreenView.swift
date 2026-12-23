import ServiceRadarAppModel
import SwiftUI

/// Shows a screen of devices, observability data or alerts.
struct ExploreScreenView: View {
    let screen: Screen
    let place: Place

    var body: some View {
        switch screen {
        case .noDashboards, .folder, .favorites, .search, .home, .dashboard, .cameras, .camera: EmptyView()
        case .list(let list): ListScreenView(screen: list, place: place)
        case .device(let device): DeviceScreenView(screen: device, place: place)
        case .interfaces(let interfaces): InterfacesView(screen: interfaces, place: place)
        case .interface(let interface): InterfaceScreenView(screen: interface, place: place)
        case .trace(let trace): TraceScreenView(screen: trace, place: place)
        case .record(let record): RecordScreenView(screen: record, place: place)
        case .alert(let alert): AlertScreenView(screen: alert, place: place)
        case .observe: ObserveMenu(place: place)
        case .editor(let editor): EditorView(editor: editor, place: place)
        case .result(let result): ResultScreenView(screen: result, place: place)
        case .savedQueries: SavedQueriesView(saved: place.screens.savedQueries, place: place)
        }
    }
}
