import AppKit

/// Reads the pasteboard once, so that macOS asks the owner whether Quickbar may. False when there is nothing to
/// read, and so no question. Blocks until the owner has answered, so not for the main thread.
public func askForPasteboardAccess(_ name: NSPasteboard.Name) -> Bool {
    PasteboardSnapshot.lock.withLock {
        for item in PasteboardSnapshot(name)?.items() ?? [] {
            guard let type = item.types.first else { continue }
            _ = item.data(type)
            return true
        }
        return false
    }
}
