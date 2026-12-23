import ServiceRadarAppModel
import SwiftUI

extension View {
    /// Beside its list, a tablet never has an empty page. The first row is open until the user chooses another one.
    func opensFirst<Row: Identifiable>(_ row: Row?, _ place: Place, open: @escaping (Row) -> Void) -> some View {
        let isWanted = place.isBesideDetail && place.screens.path(of: place.tab).isEmpty
        return onChange(of: isWanted ? row?.id : nil, initial: true) { _, wanted in
            if wanted != nil, let row { open(row) }
        }
    }
}
