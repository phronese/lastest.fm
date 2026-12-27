import AppKit
import ViewerCore

// Usage: LastestApp [--data <folder>] [--dump-status] [--try <folder>]
// --data         the scrobbler's data folder; the app remembers it
// --dump-status  print what the app would show as JSON and exit; remembers nothing
// --try          scrobble by itself in this folder, without network, Keychain or Music, and remember nothing elsewhere

func fail(_ text: String) -> Never {
    FileHandle.standardError.write(Data((text + "\n").utf8))
    exit(2)
}

var dataFolder: String?
var tryFolder: URL?
var dump = false
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--data":
        guard let path = arguments.next() else { fail("--data needs a folder") }
        dataFolder = URL(fileURLWithPath: path).path
    case "--try":
        guard let path = arguments.next() else { fail("--try needs a folder") }
        tryFolder = URL(fileURLWithPath: path)
    case "--dump-status":
        dump = true
    default:
        break  // macOS and Xcode add options of their own
    }
}

if dump {
    guard let folder = dataFolder ?? Preferences.dataFolder else { fail("--dump-status needs --data <folder>") }
    do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let status = try PythonLedgerEngine(folder: URL(fileURLWithPath: folder)).status()
        print(String(decoding: try encoder.encode(status), as: UTF8.self))
        exit(0)
    } catch {
        fail(error.localizedDescription)
    }
}

// Only for showing the Python version. A stored native mode stays as it is.
if let dataFolder, tryFolder == nil { Preferences.dataFolder = dataFolder }

let application = NSApplication.shared
let delegate = AppDelegate(tryFolder: tryFolder)
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
