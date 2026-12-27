import AppKit
import SwiftUI

extension Color {
    /// #D92323. Only for the key moments: what plays now, the main button and what asks for attention.
    static let accentRed = Color(red: 217 / 255, green: 35 / 255, blue: 35 / 255)

    /// The same red for small text. On a dark background #D92323 is too dark to read, so it gets lighter there.
    static let accentRedText = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 107 / 255, blue: 100 / 255, alpha: 1)
            : NSColor(srgbRed: 217 / 255, green: 35 / 255, blue: 35 / 255, alpha: 1)
    })
}

/// Distances on a grid of 8 points. An inner corner is the outer corner minus the space between them.
enum Metrics {
    static let width = 320.0
    static let gutter = 8.0
    static let margin = 16.0       // where text starts: the gutter plus the padding of a row
    static let cardRadius = 14.0
    static let rowRadius = 10.0
}

enum Motion {
    /// A spring without overshoot. It continues from where things are when it is interrupted.
    static func content(reduced: Bool) -> Animation {
        reduced ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 1)
    }

    static func arrival(reduced: Bool) -> AnyTransition {
        reduced ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .top))
    }
}
