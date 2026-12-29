import AppKit

/// The app was called Quickbar before. What that one kept is taken over at the first start.
enum OldName {
    enum Problem: Error {
        case isRunning
        case notMoved(any Error)

        var text: String {
            switch self {
            case .isRunning: "Quit Quickbar, then open Glint again. Glint is its new name and takes over its history."
            case .notMoved(let error):
                "The history and settings of Quickbar could not be moved to Glint. \(error.localizedDescription)"
            }
        }
    }

    static let identifier = "page.abrar.quickbar"

    /// Moves the old data folder to the new name, unless there is something with that name.
    ///
    /// The app must not go on after an error: it would make a new folder, and the old one would never be moved.
    static func moveData(
        in support: URL = .applicationSupportDirectory,
        isRunning: () -> Bool = { !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty }
    ) throws(Problem) {
        let old = support.appending(path: "Quickbar"), new = support.appending(path: "Glint")
        let files = FileManager.default
        guard files.fileExists(atPath: old.path), !files.fileExists(atPath: new.path) else { return }
        // It would go on writing to the old place.
        if isRunning() { throw .isRunning }
        do { try files.moveItem(at: old, to: new) } catch { throw .notMoved(error) }
    }
}
