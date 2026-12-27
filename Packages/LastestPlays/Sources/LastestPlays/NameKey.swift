import Foundation

/// Title and artist in the form used to compare tracks: no case, no accents, no spaces, no punctuation.
public struct NameKey: Hashable, Sendable {
    public let title: String
    public let artist: String

    public init(title: String?, artist: String?) {
        self.title = Self.normalise(title)
        self.artist = Self.normalise(artist)
    }

    /// The order matters: decompose, fold case, then keep only letters and numbers.
    public static func normalise(_ text: String?) -> String {
        let folded = (text ?? "").decomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: nil)
        var kept = String.UnicodeScalarView()
        for scalar in folded.unicodeScalars where isLetterOrNumber(scalar) {
            kept.append(contentsOf: fold(scalar))
        }
        return String(kept)
    }

    /// The few letters that Foundation folds differently from the Unicode rules. They matter only for getting the same
    /// key as the Python original.
    private static func fold(_ scalar: Unicode.Scalar) -> String.UnicodeScalarView {
        switch scalar.value {
        case 0x1C80...0x1C88:  // old Cyrillic letter forms
            return scalar.properties.uppercaseMapping.lowercased().unicodeScalars
        case 0x13F8...0x13FD, 0xAB70...0xABBF:  // Cherokee folds to capitals
            return scalar.properties.uppercaseMapping.unicodeScalars
        default:
            return String(scalar).unicodeScalars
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
