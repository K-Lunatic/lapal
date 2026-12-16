import AppKit
import SwiftUI

/// Lapal's colours: ink (near black, light grey in dark mode) for emphasis and selection, brass for the rare accent.
/// Used instead of the system blue so the app reads as one quiet, tailored piece.
extension Color {
    static let ink = Color(nsColor: NSColor(name: "LapalInk") { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.92, alpha: 1) : NSColor(white: 0.11, alpha: 1)
    })
    static let brass = Color(red: 0.66, green: 0.52, blue: 0.29)
}

extension ShapeStyle where Self == Color {
    static var ink: Color { Color.ink }
    static var brass: Color { Color.brass }
}
