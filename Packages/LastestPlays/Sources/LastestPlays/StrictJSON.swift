import Foundation

/// A small JSON reader for the event file. JSONSerialization is more forgiving: it can accept a damaged line (stray
/// zero bytes, for example) and return an event that never happened. This one accepts exactly what the Python original does,
/// and like Python it keeps the last value when a key occurs twice.
struct StrictJSON {
    private struct Invalid: Error {}
    private let bytes: [UInt8]
    private var i = 0

    /// Returns [String: Any], [Any], String, Double, Bool or NSNull. Nil when the line is not valid UTF-8 or not JSON.
    static func parse(_ line: Data) -> Any? {
        guard String(data: line, encoding: .utf8) != nil else { return nil }
        var reader = StrictJSON(bytes: Array(line))
        guard let value = try? reader.value(depth: 0) else { return nil }
        reader.skipSpace()
        return reader.i == reader.bytes.count ? value : nil
    }

    private init(bytes: [UInt8]) { self.bytes = bytes }

    private var next: UInt8? { i < bytes.count ? bytes[i] : nil }

    private mutating func skipSpace() {
        while let c = next, c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D { i += 1 }
    }

    private mutating func take(_ text: StaticString) -> Bool {
        let word = UnsafeBufferPointer(start: text.utf8Start, count: text.utf8CodeUnitCount)
        guard bytes[i...].starts(with: word) else { return false }
        i += word.count
        return true
    }

    private mutating func value(depth: Int) throws -> Any {
        guard depth < 100 else { throw Invalid() }
        skipSpace()
        if take("{") { return try object(depth: depth) }
        if take("[") { return try array(depth: depth) }
        if take("\"") { return try string() }
        if take("true") { return true }
        if take("false") { return false }
        if take("null") { return NSNull() }
        // Not JSON, but Python reads and writes them.
        if take("NaN") { return Double.nan }
        if take("Infinity") { return Double.infinity }
        if take("-Infinity") { return -Double.infinity }
        return try number()
    }

    private mutating func object(depth: Int) throws -> [String: Any] {
        var out: [String: Any] = [:]
        skipSpace()
        if take("}") { return out }
        while true {
            skipSpace()
            guard take("\"") else { throw Invalid() }
            let key = try string()
            skipSpace()
            guard take(":") else { throw Invalid() }
            out[key] = try value(depth: depth + 1)
            skipSpace()
            if take("}") { return out }
            guard take(",") else { throw Invalid() }
        }
    }

    private mutating func array(depth: Int) throws -> [Any] {
        var out: [Any] = []
        skipSpace()
        if take("]") { return out }
        while true {
            out.append(try value(depth: depth + 1))
            skipSpace()
            if take("]") { return out }
            guard take(",") else { throw Invalid() }
        }
    }

    /// The rest of a string, after the opening quote.
    private mutating func string() throws -> String {
        var units: [UInt16] = []   // escapes are UTF-16
        var plain = i
        func text(_ range: Range<Int>) -> String.UTF16View { String(decoding: bytes[range], as: UTF8.self).utf16 }
        while let c = next {
            switch c {
            case UInt8(ascii: "\""):
                units.append(contentsOf: text(plain..<i))
                i += 1
                return String(decoding: units, as: UTF16.self)
            case UInt8(ascii: "\\"):
                units.append(contentsOf: text(plain..<i))
                i += 1
                units.append(try escape())
                plain = i
            case 0..<0x20:
                throw Invalid()
            default:
                i += 1
            }
        }
        throw Invalid()
    }

    private mutating func escape() throws -> UInt16 {
        guard let c = next else { throw Invalid() }
        i += 1
        switch c {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): return UInt16(c)
        case UInt8(ascii: "b"): return 0x08
        case UInt8(ascii: "f"): return 0x0C
        case UInt8(ascii: "n"): return 0x0A
        case UInt8(ascii: "r"): return 0x0D
        case UInt8(ascii: "t"): return 0x09
        case UInt8(ascii: "u"):
            guard i + 4 <= bytes.count else { throw Invalid() }
            var unit: UInt16 = 0
            for digit in bytes[i..<i + 4] {
                guard let n = Character(UnicodeScalar(digit)).hexDigitValue else { throw Invalid() }
                unit = unit << 4 | UInt16(n)
            }
            i += 4
            return unit
        default: throw Invalid()
        }
    }

    private mutating func number() throws -> Double {
        let from = i
        func digit(_ c: UInt8?) -> Bool { c.map { (0x30...0x39).contains($0) } ?? false }
        func at(_ index: Int) -> UInt8? { index < bytes.count ? bytes[index] : nil }
        _ = take("-")
        guard digit(next) else { throw Invalid() }
        if !take("0") { while digit(next) { i += 1 } }
        if next == UInt8(ascii: "."), digit(at(i + 1)) {
            i += 1
            while digit(next) { i += 1 }
        }
        if next == UInt8(ascii: "e") || next == UInt8(ascii: "E") {
            let sign = at(i + 1) == UInt8(ascii: "+") || at(i + 1) == UInt8(ascii: "-") ? 1 : 0
            if digit(at(i + 1 + sign)) {
                i += 1 + sign
                while digit(next) { i += 1 }
            }
        }
        guard let number = Double(String(decoding: bytes[from..<i], as: UTF8.self)) else { throw Invalid() }
        return number
    }
}
