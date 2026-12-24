extension [PanelLayout] {
    /// Where the horizontal lines of the grid are, from the top. A panel reaches from line `y` to
    /// line `y + height`. Lines are at least `rowHeight` apart, and further when a panel needs more
    /// than its rows give it: `needed` is the height of each panel's content.
    public func gridLines(needed: [Double], rowHeight: Double) -> [Double] {
        var lines = [0.0]
        for line in 1..<((map { $0.y + $0.height }.max() ?? 0) + 1) {
            let bottoms = indices.filter { self[$0].y + self[$0].height == line }.map { lines[self[$0].y] + needed[$0] }
            lines.append(Swift.max(lines[line - 1] + rowHeight, bottoms.max() ?? 0))
        }
        return lines
    }
}
