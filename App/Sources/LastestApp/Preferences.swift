import Foundation
import ViewerCore

enum Preferences {
    static var dataFolder: String? {
        get { UserDefaults.standard.string(forKey: "dataFolder").flatMap { $0.isEmpty ? nil : $0 } }
        set { UserDefaults.standard.set(newValue, forKey: "dataFolder") }
    }

    /// Stored at the end of the first run or of a move, see `EngineMode.choose`.
    static var mode: EngineMode {
        get { .choose(stored: UserDefaults.standard.string(forKey: "engineMode"), pythonFolder: dataFolder) }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "engineMode") }
    }

    /// Also the name under which the keys are in the Keychain. A build without a bundle, for trying things out, gets
    /// its own.
    static var identity: String { Bundle.main.bundleIdentifier ?? "fm.lastest.viewer.debug" }

    /// Where native mode keeps its ledger and event file.
    static var nativeFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(identity)
    }

    static var username: String {
        get { UserDefaults.standard.string(forKey: "lastfmUsername") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "lastfmUsername") }
    }

    /// On until somebody turns it off.
    static var looksUpCovers: Bool {
        get { UserDefaults.standard.object(forKey: "looksUpCovers") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "looksUpCovers") }
    }

    /// On until somebody turns it off.
    static var looksForNewVersion: Bool {
        get { UserDefaults.standard.object(forKey: "looksForNewVersion") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "looksForNewVersion") }
    }
}
