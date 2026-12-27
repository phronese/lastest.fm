import Foundation

/// Title and artist reduced to what must match for two plays to be the same song. The album is never compared.
public struct SongKey: Hashable, Sendable {
    public let title: String
    public let artist: String

    public init(title: String?, artist: String?) {
        self.title = Self.normalise(title)
        self.artist = Self.normalise(artist)
    }

    /// Decompose (NFKD), fold case, then keep only letters and numbers. The order matters: accents become separate
    /// marks first, so that the filter drops them.
    public static func normalise(_ text: String?) -> String {
        var out = String.UnicodeScalarView()
        for scalar in (text ?? "").decomposedStringWithCompatibilityMapping.unicodeScalars {
            out.append(contentsOf: foldCase(scalar).unicodeScalars.filter(isLetterOrNumber))
        }
        return String(out)
    }

    /// Full Unicode case folding, the same as Python's str.casefold. Going up and then down again folds everything
    /// (also ß to ss and the final sigma), except the few characters handled first.
    private static func foldCase(_ scalar: Unicode.Scalar) -> String {
        switch scalar.value {
        case 0x131: return "\u{131}"  // dotless i stays itself
        case 0x1E9E: return "ss"      // capital ß
        case 0x13A0...0x13FF, 0xAB70...0xABBF: return scalar.properties.uppercaseMapping  // Cherokee folds upwards
        default: return scalar.properties.uppercaseMapping.unicodeScalars.map(\.properties.lowercaseMapping).joined()
        }
    }

    private static func isLetterOrNumber(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }
}
