/// Who does the scrobbling: the old Python version, which the app only shows, or the app itself.
public enum EngineMode: String, Sendable {
    case python, native

    /// Without a stored choice, somebody who had connected the app to the Python version stays there. Only finishing the
    /// first run or the move stores a choice, so the mode never changes silently.
    public static func choose(stored: String?, pythonFolder: String?) -> EngineMode {
        stored.flatMap(EngineMode.init) ?? (pythonFolder?.isEmpty == false ? .python : .native)
    }
}
