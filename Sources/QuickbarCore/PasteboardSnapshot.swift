import AppKit

/// A private view of a pasteboard, through the C interface. Unlike `NSPasteboard`, it shares nothing with the
/// main thread.
struct PasteboardSnapshot {
    /// Hold it for as long as one is used. The C interface crashes when two threads use it, even with a view each.
    static let lock = NSLock()

    /// Text in the older encoding, for apps that offer nothing else. The first one says its byte order.
    private static let wideText: [NSPasteboard.PasteboardType] =
        [.init("public.utf16-external-plain-text"), .init("public.utf16-plain-text")]

    fileprivate final class Log {
        var hasData = false
    }

    struct Item {
        fileprivate let pasteboard: Pasteboard
        fileprivate let log: Log
        fileprivate let id: PasteboardItemID
        /// What the app offers, and text and file addresses that macOS makes from that.
        let types: Set<NSPasteboard.PasteboardType>

        var hasText: Bool { types.contains(.string) || !types.isDisjoint(with: wideText) }

        /// Waits until the app that copied delivers it.
        func data(_ type: NSPasteboard.PasteboardType) -> Data? {
            var data: CFData?
            let status = PasteboardCopyItemFlavorData(pasteboard, id, type.rawValue as CFString, &data)
            guard status == noErr, let data else { return nil }
            log.hasData = true
            return data as Data
        }

        /// In UTF-8.
        func text() -> Data? {
            if types.contains(.string) { return data(.string) }
            guard let type = wideText.first(where: types.contains), let data = data(type) else { return nil }
            let hasOrder = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff])
            return String(data: data, encoding: hasOrder ? .utf16 : .utf16LittleEndian).map { Data($0.utf8) }
        }
    }

    private let pasteboard: Pasteboard
    private let log = Log()
    /// Whether any data that was asked for was there.
    var hasGivenData: Bool { log.hasData }

    init?(_ name: NSPasteboard.Name) {
        // The C interface has its own name for the one that everything is copied to.
        let name = name == .general ? kPasteboardClipboard : name.rawValue
        var pasteboard: Pasteboard?
        guard PasteboardCreate(name as CFString, &pasteboard) == noErr, let pasteboard else { return nil }
        self.pasteboard = pasteboard
        PasteboardSynchronize(pasteboard)
    }

    /// Since the last call, or since this was made. Adding a type to the same content does not count.
    /// A type that was added is often only seen by a new view.
    func hasChanged() -> Bool { PasteboardSynchronize(pasteboard).contains(.modified) }

    func items() -> [Item] {
        (ids() ?? []).map { id in
            let types = (types(id) ?? []).filter { type in
                // macOS offers every image in twenty formats, most of them made only when asked.
                type == .string || type == .fileURL || !isMadeByMacOS(type, id)
            }
            return Item(pasteboard: pasteboard, log: log, id: id, types: Set(types))
        }
    }

    /// Whether any item has a type that says not to save it. Reads no content.
    /// Also true when that cannot be told.
    func isMarked() -> Bool {
        guard let ids = ids() else { return true }
        return ids.contains { id in
            types(id).map { !PasteboardReader.markers.isDisjoint(with: $0.map(\.rawValue)) } ?? true
        }
    }

    /// Nil when any of them cannot be listed.
    private func ids() -> [PasteboardItemID]? {
        var count = 0
        guard PasteboardGetItemCount(pasteboard, &count) == noErr else { return nil }
        var ids: [PasteboardItemID] = []
        for index in 0..<count {
            var id: PasteboardItemID?
            guard PasteboardGetItemIdentifier(pasteboard, index + 1, &id) == noErr, let id else { return nil }
            ids.append(id)
        }
        return ids
    }

    /// Nil when they cannot be listed.
    private func types(_ id: PasteboardItemID) -> [NSPasteboard.PasteboardType]? {
        var types: CFArray?
        guard PasteboardCopyItemFlavors(pasteboard, id, &types) == noErr else { return nil }
        return (types as? [String])?.map { .init($0) }
    }

    private func isMadeByMacOS(_ type: NSPasteboard.PasteboardType, _ id: PasteboardItemID) -> Bool {
        var flags = PasteboardFlavorFlags()
        let status = PasteboardGetItemFlavorFlags(pasteboard, id, type.rawValue as CFString, &flags)
        return status == noErr && flags.contains(.systemTranslated)
    }
}
