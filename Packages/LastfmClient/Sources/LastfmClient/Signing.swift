import CryptoKit
import Foundation

public enum Signing {
    private static let unsigned: Set<String> = ["format", "callback", "api_sig"]

    /// The sorted key and value pairs, without the secret.
    public static func signatureBase(_ params: [String: String]) -> String {
        params.keys.filter { !unsigned.contains($0) }
            // Plain code point order, as Python sorts: "artist[10]" before "artist[2]".
            .sorted { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) { $0.value < $1.value } }
            .map { $0 + params[$0]! }
            .joined()
    }

    /// Last.fm api_sig: lowercase hex md5 of the signature base followed by the secret, as UTF-8.
    public static func apiSig(_ params: [String: String], secret: String) -> String {
        Insecure.MD5.hash(data: Data((signatureBase(params) + secret).utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// `application/x-www-form-urlencoded`, like Python's `urlencode`.
    static func formEncode(_ params: [String: String]) -> String {
        let safe = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-~ ")
        func quote(_ s: String) -> String {
            s.addingPercentEncoding(withAllowedCharacters: safe)!.replacingOccurrences(of: " ", with: "+")
        }
        return params.keys.sorted().map { "\(quote($0))=\(quote(params[$0]!))" }.joined(separator: "&")
    }
}
