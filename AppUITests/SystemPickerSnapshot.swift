import Foundation

/// Parse only the explicitly identified PhotosUI grid geometry. These remote
/// views can be present in an XCUI snapshot but report no accessible hit point.
struct SystemPickerSnapshot {
    let window: CGRect
    let choice: CGRect?
    let cancellation: CGRect?
    let confirmation: CGRect?

    init?(_ snapshot: String, kind: String) {
        let lines = snapshot.components(separatedBy: .newlines)
        guard let windowLine = lines.first(where: { $0.contains("Window (Main),") }),
              let window = Self.frame(windowLine),
              let barIndex = lines.firstIndex(where: {
                  $0.contains("NavigationBar,") && $0.contains("identifier: 'Photos'")
              }) else { return nil }
        let barIndent = Self.indent(lines[barIndex])
        let barChildren = lines.dropFirst(barIndex + 1).prefix { Self.indent($0) > barIndent }
        guard barChildren.contains(where: { $0.contains("Button,") && $0.contains("identifier: 'Cancel'") }),
              let gridIndex = lines.firstIndex(where: {
                  $0.contains("identifier: 'PXGGridLayout-Group'")
              }), let grid = Self.frame(lines[gridIndex]) else { return nil }
        let gridIndent = Self.indent(lines[gridIndex])
        let gridChildren = lines.dropFirst(gridIndex + 1).prefix { Self.indent($0) > gridIndent }
        self.window = window
        choice = gridChildren.compactMap { line -> CGRect? in
            guard line.contains("Image,"), line.contains("identifier: 'PXGGridLayout-Info'"),
                  line.contains("label: '\(kind),"), let rect = Self.frame(line),
                  grid.contains(CGPoint(x: rect.midX, y: rect.midY)),
                  window.contains(CGPoint(x: rect.midX, y: rect.midY)) else { return nil }
            return rect
        }.first
        cancellation = barChildren.compactMap { line -> CGRect? in
            guard line.contains("Button,"), !line.contains("Disabled"),
                  line.contains("identifier: 'Cancel'"), let rect = Self.frame(line),
                  window.contains(CGPoint(x: rect.midX, y: rect.midY)) else { return nil }
            return rect
        }.first
        confirmation = barChildren.compactMap { line -> CGRect? in
            guard line.contains("Button,"), !line.contains("Disabled"),
                  (line.contains("label: 'Done'") || line.contains("label: 'Add")),
                  let rect = Self.frame(line),
                  window.contains(CGPoint(x: rect.midX, y: rect.midY)) else { return nil }
            return rect
        }.first
    }

    private static func indent(_ line: String) -> Int { line.prefix { $0 == " " }.count }

    private static func frame(_ line: String) -> CGRect? {
        let expression = try! NSRegularExpression(pattern: #"\{\{(-?[0-9.]+), (-?[0-9.]+)\}, \{([0-9.]+), ([0-9.]+)\}\}"#)
        let value = line as NSString
        guard let match = expression.firstMatch(in: line, range: NSRange(location: 0, length: value.length)),
              match.numberOfRanges == 5 else { return nil }
        let numbers = (1...4).compactMap { Double(value.substring(with: match.range(at: $0))) }
        guard numbers.count == 4, numbers.allSatisfy(\.isFinite), numbers[2] > 0, numbers[3] > 0 else { return nil }
        return CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
    }
}
