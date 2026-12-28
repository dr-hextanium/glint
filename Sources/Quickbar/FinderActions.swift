import AppKit
import QuickbarCore
import os

/// What can be done with an app, a folder and the Trash. The stored functions are everything that reaches outside Quickbar,
/// so tests replace them.
@MainActor struct FinderActions {
    private nonisolated static let log = Logger(subsystem: "page.abrar.quickbar", category: "actions")

    typealias Launch = @MainActor (URL, NSWorkspace.OpenConfiguration, @escaping @Sendable ((any Error)?) -> Void) -> Void
    /// Gets nil when it worked. May run on any thread.
    typealias Done = @Sendable ((any Error)?) -> Void

    /// Opens the app, or brings it to the front. The function gets a message to show if that fails.
    var open: (AppEntry, @escaping @MainActor (String) -> Void) -> Void
    /// Shows a file in Finder.
    var reveal: (URL) -> Void
    /// Shows Finder's info window.
    var showInfo: @MainActor (URL, @escaping Done) -> Void
    var isRunning: (AppEntry) -> Bool
    /// False if the app cannot be asked to quit.
    var quit: (AppEntry) -> Bool
    var trash: (URL, @escaping Done) -> Void
    /// Puts text on the pasteboard. False if that fails.
    var copy: (String) -> Bool
    /// Opens a folder with an app, or with Finder.
    var openFolder: @MainActor (_ folder: URL, _ app: URL?, @escaping Done) -> Void
    /// Where Ghostty is, if it is installed.
    var ghostty: () -> URL?
    /// Gets a message to show.
    var onFailure: @MainActor (String) -> Void = { _ in }

    static let live = FinderActions(
        open: { openApp($0, onFailure: $1) },
        reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        showInfo: showInfoWindow,
        isRunning: { !running($0).isEmpty },
        quit: { app in running(app).map { $0.terminate() }.allSatisfy { $0 } },
        trash: { url, done in NSWorkspace.shared.recycle([url]) { @Sendable _, error in done(error) } },
        copy: { copy($0, to: .general) },
        openFolder: openFolder,
        ghostty: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.mitchellh.ghostty") })

    /// What Enter does. Made for every result on every keystroke, so it looks at nothing.
    func mainAction(for app: AppEntry) -> Action {
        Action(
            id: "open", title: "Open Application", symbol: "arrow.up.forward.app",
            shortcut: Shortcut(key: "\r", modifiers: []), confirm: nil
        ) { [open, onFailure] in open(app, onFailure) }
    }

    /// The rest, in the order they are listed. Looks at the disk and the running apps.
    func otherActions(for app: AppEntry, usage: UsageStore) -> [Action] {
        let (name, url, path) = (app.name, app.url, app.url.path)
        let onFailure = onFailure

        func action(
            _ id: String, _ title: String, _ symbol: String, _ shortcut: Shortcut? = nil, confirm: String? = nil,
            keepsOpen: Bool = false, perform: @escaping @MainActor () -> Void
        ) -> Action {
            Action(
                id: id, title: title, symbol: symbol, shortcut: shortcut, confirm: confirm, keepsOpen: keepsOpen,
                perform: perform)
        }

        var actions = [
            // Finder does nothing at all for a missing file, so these check first.
            action("show", "Show in Finder", "folder", Shortcut(key: "\r", modifiers: .command)) { [reveal] in
                guard Self.exists(url) else { return onFailure("Could not show \(name) in Finder.") }
                reveal(url)
            },
            action("info", "Show Info in Finder", "info.circle", Shortcut(key: "i", modifiers: .command)) { [showInfo] in
                let message = "Could not show info for \(name)."
                guard Self.exists(url) else { return onFailure(message) }
                showInfo(url, reporting(message))
            },
            action(
                "contents", "Show Package Contents", "shippingbox", Shortcut(key: "i", modifiers: [.option, .command])
            ) { [reveal] in
                // iPhone apps have a Wrapper folder instead.
                let folders = ["Contents", "Wrapper"].map { url.appending(path: $0, directoryHint: .isDirectory) }
                guard let folder = folders.first(where: Self.exists) else {
                    return onFailure("Could not show the contents of \(name).")
                }
                reveal(folder)
            },
            favoriting(path, usage),
            copying("copyName", "Copy Name", name),
            copying("copyPath", "Copy Path", path),
        ]
        if let bundleID = app.bundleID {
            actions.append(copying("copyBundleID", "Copy Bundle Identifier", bundleID))
        }
        if app.bundleID != "com.apple.finder", isRunning(app) {
            actions.append(action("quit", "Quit", "xmark.circle") { [quit] in
                if !quit(app) { onFailure("Could not quit \(name).") }
            })
        }
        actions.append(resetting(path, usage))
        // Safari's entry in /Applications is a link into /System.
        if !url.resolvingSymlinksInPath().path.hasPrefix("/System/") {
            actions.append(action(
                "trash", "Move to Trash", "trash", confirm: "Move \(name) to Trash? Press Enter again"
            ) { [trash] in
                trash(url, reporting("Could not move \(name) to Trash."))
            })
        }
        return actions
    }

    // MARK: Shared with folders and the Trash

    func copying(_ id: String, _ title: String, _ text: String) -> Action {
        Action(id: id, title: title, symbol: "doc.on.doc", shortcut: nil, confirm: nil) { [copy, onFailure] in
            if !copy(text) { onFailure("Could not copy.") }
        }
    }

    func favoriting(_ id: String, _ usage: UsageStore) -> Action {
        Action(
            id: "favorite", title: usage.favorites.contains(id) ? "Remove from Favorites" : "Add to Favorites",
            symbol: "star", shortcut: Shortcut(key: "f", modifiers: [.shift, .command]), confirm: nil, keepsOpen: true
        ) { usage.toggleFavorite(id: id) }
    }

    func resetting(_ id: String, _ usage: UsageStore) -> Action {
        Action(
            id: "reset", title: "Reset Ranking", symbol: "arrow.counterclockwise", shortcut: nil, confirm: nil,
            keepsOpen: true
        ) { usage.reset(id: id) }
    }

    /// Shows `message` for an error, or how to allow what macOS denied.
    func reporting(_ message: String) -> Done {
        { [onFailure] error in
            guard let error else { return }
            Self.log.error("An action failed: \(error)")
            let isDenied = (error as? ScriptError)?.isPermissionDenied ?? false
            Task { @MainActor in onFailure(isDenied ? Self.permissionMessage : message) }
        }
    }

    static let permissionMessage =
        "Allow Quickbar to control Finder in System Settings, Privacy & Security, Automation."

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    // MARK: Outside Quickbar

    /// Opens the app, or brings it to the front. `onFailure` gets a message to show. Tests replace `launch`.
    static func openApp(
        _ app: AppEntry,
        launch: Launch = { url, configuration, done in
            NSWorkspace.shared.openApplication(at: url, configuration: configuration) { done($1) }
        },
        onFailure: @escaping @MainActor (String) -> Void
    ) {
        let name = app.name
        // Checked first: macOS shows its own alert for a missing file, on top of ours.
        guard exists(app.url) else { return onFailure("Could not open \(name).") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = false
        launch(app.url, configuration) { error in
            guard let error else { return }
            log.error("Opening an app failed: \(error)")
            Task { @MainActor in onFailure("Could not open \(name).") }
        }
    }

    private static func openFolder(_ folder: URL, with app: URL?, _ done: @escaping Done) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = false
        if let app {
            NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: configuration) { done($1) }
        } else {
            NSWorkspace.shared.open(folder, configuration: configuration) { done($1) }
        }
    }

    static func copy(_ text: String, to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    private static func running(_ app: AppEntry) -> [NSRunningApplication] {
        guard let bundleID = app.bundleID else { return [] }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        let copies = copies(
            of: app.url, among: running.compactMap(\.bundleURL),
            installed: NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleID))
        return running.filter { $0.bundleURL.map(copies.contains) ?? false }
    }

    /// Which of `places`, where something with the same bundle identifier runs, belong to this app.
    /// Its own location if it runs from there. Otherwise only what an updater keeps in Application Support, as
    /// Discord's does. Any other copy, such as a download or a build, is not this app.
    /// `installed` has every copy that macOS knows, the one it opens first. What runs in Application Support belongs
    /// to only one of those in an Applications folder.
    static func copies(
        of app: URL, among places: [URL], installed: @autoclosure () -> [URL] = []
    ) -> [URL] {
        func path(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
        let own = path(app)
        let exact = places.filter { path($0) == own }
        guard exact.isEmpty else { return exact }
        let support = path(URL.homeDirectory.appending(path: "Library/Application Support")) + "/"
        let found = places.filter { path($0).hasPrefix(support) }
        guard !found.isEmpty else { return [] }
        let folders = ["/Applications/", path(URL.homeDirectory.appending(path: "Applications")) + "/"]
        let first = installed().map(path).first { place in folders.contains { place.hasPrefix($0) } }
        return first == nil || first == own ? found : []
    }

    /// In a process of its own, because the first time macOS asks the owner for permission and the script waits.
    private static func showInfoWindow(_ url: URL, _ done: @escaping Done) {
        let script = """
            on run arguments
                set theFile to (POSIX file (item 1 of arguments)) as alias
                tell application "Finder"
                    activate
                    open information window of theFile
                end tell
            end run
            """
        run("/usr/bin/osascript", ["-e", script, url.path], done)
    }

    /// Runs a program. `done` gets what it wrote as its error if it fails.
    nonisolated static func run(_ program: String, _ arguments: [String], _ done: @escaping Done) {
        let process = Process()
        let errors = Pipe()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        let output = errors.fileHandleForReading
        process.terminationHandler = { process in
            guard process.terminationStatus != 0 else { return done(nil) }
            let text = (try? output.readToEnd()).flatMap { String(decoding: $0, as: UTF8.self) }
            done(ScriptError(status: process.terminationStatus, output: text ?? ""))
        }
        do { try process.run() } catch { done(error) }
    }

    struct ScriptError: Error {
        let status: Int32
        /// What the script wrote as its error.
        let output: String

        /// Whether the owner does not let Quickbar control the other app.
        var isPermissionDenied: Bool {
            // The number ends the line. A file name could contain it elsewhere.
            output.split(whereSeparator: \.isNewline).contains { $0.hasSuffix("(-1743)") }
        }
    }
}
