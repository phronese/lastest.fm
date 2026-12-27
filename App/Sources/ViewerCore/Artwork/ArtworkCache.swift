import Foundation

/// Small covers on disk, plus empty files that say "there is none", which count for 7 days. The system may empty the
/// Caches folder at any time, so a file that is gone is simply a cover that is not known yet.
struct ArtworkCache {
    static let missLifetime = 7 * 86400.0

    let folder: URL
    var maxFiles = 2000
    var maxBytes = 100_000_000

    private func image(_ key: String) -> URL { folder.appendingPathComponent(key + ".jpg") }
    private func miss(_ name: String) -> URL { folder.appendingPathComponent(name + ".none") }

    func data(_ key: String) -> Data? { try? Data(contentsOf: image(key)) }

    func store(_ data: Data, _ key: String) { write(data, image(key)) }

    /// `name` says who has no cover: the same album can be missing in Music and still be found at Apple.
    func storeMiss(_ name: String, now: Date) {
        write(Data(), miss(name))
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: miss(name).path)
    }

    func isMissing(_ name: String, now: Date) -> Bool {
        guard let at = (try? FileManager.default.attributesOfItem(atPath: miss(name).path))?[.modificationDate] as? Date else { return false }
        return abs(now.timeIntervalSince(at)) < Self.missLifetime
    }

    private func write(_ data: Data, _ url: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        trim()
    }

    /// Removes the oldest files until the folder is within its limits again.
    private func trim() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)) else { return }
        var files = urls.compactMap { url in
            (try? url.resourceValues(forKeys: keys)).map { (url: url, at: $0.contentModificationDate ?? .distantPast, size: $0.fileSize ?? 0) }
        }
        var bytes = files.reduce(0) { $0 + $1.size }
        guard files.count > maxFiles || bytes > maxBytes else { return }
        files.sort { $0.at > $1.at }
        while let oldest = files.last, files.count > maxFiles || bytes > maxBytes {
            try? FileManager.default.removeItem(at: oldest.url)
            bytes -= oldest.size
            files.removeLast()
        }
    }
}
