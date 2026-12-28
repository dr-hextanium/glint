import Carbon.HIToolbox
import Foundation
import QuickbarCore
import os

/// What the owner can change in the settings window.
struct Settings: Codable, Equatable {
    static let retentionRange = 1...365

    var barHotKey = KeyCombo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
    /// Opens the clipboard history.
    var clipboardHotKey = KeyCombo(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | shiftKey))
    /// Nil keeps everything, until the owner chooses a time.
    var retentionDays: Int? = 90
    /// Bundle identifiers of apps whose copies are not saved.
    var ignoredApps = ["com.apple.Passwords", "com.apple.Passwords.MenuBarExtra"]
    /// Paths of folders that the bar finds besides the usual ones.
    var folders: [String] = []
    /// What the owner chose. macOS has the last word, so the window asks it.
    var startsAtLogin = false
    /// The calculator tries postfix first.
    var usesRPN = false

    init() {}

    /// Missing values, as in the file of an older version, get their defaults. So do impossible ones, except that
    /// no time to keep the history is made up: a wrong one deletes it.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let bar = try values.decodeIfPresent(KeyCombo.self, forKey: .barHotKey)
        let clipboard = try values.decodeIfPresent(KeyCombo.self, forKey: .clipboardHotKey)
        if let bar, bar.isAllowed { barHotKey = bar }
        if let clipboard, clipboard.isAllowed { clipboardHotKey = clipboard }
        retentionDays = try values.decodeIfPresent(Int.self, forKey: .retentionDays)
            .flatMap { Self.retentionRange.contains($0) ? $0 : nil }
        ignoredApps = Self.unique(try values.decodeIfPresent([String].self, forKey: .ignoredApps) ?? ignoredApps)
        folders = Self.unique(try values.decodeIfPresent([String].self, forKey: .folders) ?? folders)
        startsAtLogin = try values.decodeIfPresent(Bool.self, forKey: .startsAtLogin) ?? startsAtLogin
        usesRPN = try values.decodeIfPresent(Bool.self, forKey: .usesRPN) ?? usesRPN
    }

    subscript(name: HotKeys.Name) -> KeyCombo {
        get { name == .bar ? barHotKey : clipboardHotKey }
        set { if name == .bar { barHotKey = newValue } else { clipboardHotKey = newValue } }
    }

    static func clamp(_ days: Int) -> Int { min(max(days, retentionRange.lowerBound), retentionRange.upperBound) }

    /// In the order they were added.
    static func unique(_ list: [String]) -> [String] {
        var seen: Set<String> = []
        return list.filter { seen.insert($0).inserted }
    }
}

/// Keeps the settings in a JSON file.
@MainActor final class SettingsStore {
    private static let log = Logger(subsystem: "page.abrar.quickbar", category: "settings")

    private static let damagedPrefix = "settings-damaged-"

    private(set) var settings = Settings()
    enum Reset { case unreadable, missing }

    /// Set when the file could not be read, and was moved aside, or is missing beside a clipboard history. The
    /// defaults are used then, but the history is kept until the owner chooses a time.
    private(set) var reset: Reset?
    var wasReset: Bool { reset != nil }

    private let file: URL
    /// The damaged file is still in place.
    private var needsMoving = false
    private var isNew = false

    init(file: URL) {
        self.file = file
        do {
            settings = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile
            where !hasDamagedFile() && !ClipboardStore.hasHistory(in: file.deletingLastPathComponent()) {
            // The first launch.
            isNew = true
        } catch {
            Self.log.error("Reading the settings failed, using the defaults: \(error)")
            needsMoving = FileManager.default.fileExists(atPath: file.path)
            reset = needsMoving || hasDamagedFile() ? .unreadable : .missing
            settings.retentionDays = nil
            // `settle` saves the other kind. Until then the next launch finds the file missing again.
            guard reset == .unreadable else { return }
            // Saved at once, or the next launch would take the missing file for the first one.
            do { try change { _ in } } catch { Self.log.error("Resetting the settings failed: \(error)") }
        }
    }

    /// Ends `.missing`, once it is known whether the default time would delete something.
    func settle(useDefault: Bool) {
        guard reset == .missing else { return }
        // A time that was chosen meanwhile stays.
        let days = useDefault ? settings.retentionDays ?? Settings().retentionDays : settings.retentionDays
        if days != nil { reset = nil }
        do { try change { $0.retentionDays = days } } catch { Self.log.error("Saving the settings failed: \(error)") }
    }

    /// Call it before there is a history. From then on a missing file means that it was deleted.
    func saveIfNew() {
        guard isNew else { return }
        do { try change { _ in } } catch { Self.log.error("Saving the first settings failed: \(error)") }
    }

    /// The change counts until the app quits, even when saving it fails.
    func change(_ body: (inout Settings) -> Void) throws {
        body(&settings)
        // Never replaces a file that could not be read.
        try moveAside()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(settings)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: .atomic)
        isNew = false
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// One was moved aside, but the new file could not be written.
    private func hasDamagedFile() -> Bool {
        let names = try? FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        return names?.contains { $0.hasPrefix(Self.damagedPrefix) } ?? false
    }

    private func moveAside() throws {
        guard needsMoving else { return }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss-SSS"
        let name = "\(Self.damagedPrefix)\(formatter.string(from: Date())).json"
        try FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appending(path: name))
        needsMoving = false
    }
}
