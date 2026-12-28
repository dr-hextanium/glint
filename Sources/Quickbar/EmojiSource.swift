import AppKit
import QuickbarCore
import os

/// The emoji behind a colon. `BarController` shows them in the grid.
@MainActor final class EmojiSource: ResultSource {
    private static let log = Logger(subsystem: "page.abrar.quickbar", category: "emoji")

    var index = EmojiIndex([]) { didSet { makeItems() } }
    /// Runs when there is more to show.
    var onChange: () -> Void = {}
    /// Until everything is read and drawn.
    private(set) var isLoading = true

    private let usage: UsageStore
    private let paste: @MainActor (String) -> Void
    private let copy: @MainActor (String) -> Void
    private var images: [String: CGImage] = [:] { didSet { makeItems() } }
    /// In the order of the index. Made ahead, because a colon lists all of them at once.
    private var items: [ResultItem] = []

    init(usage: UsageStore, paste: @escaping @MainActor (String) -> Void, copy: @escaping @MainActor (String) -> Void) {
        self.usage = usage
        self.paste = paste
        self.copy = copy
    }

    /// Reads and draws the emoji in the background.
    func load() async {
        defer { isLoading = false }
        do {
            index = try await Task.detached(priority: .utility) { try EmojiIndex.load() }.value
        } catch {
            return Self.log.error("Reading the emoji failed: \(error)")
        }
        onChange()
        let symbols = index.emoji.map(\.symbol)
        images = await Task.detached(priority: .utility) { EmojiImages.draw(symbols) }.value
        onChange()
    }

    func results(for query: String) -> [ResultItem] {
        guard query.hasPrefix(":") else { return [] }
        return index.places(String(query.dropFirst()), usage: usage).map { items[$0] }
    }

    private func makeItems() { items = index.emoji.map(item) }

    private func item(_ emoji: Emoji) -> ResultItem {
        let symbol = emoji.symbol
        let size = NSSize(width: EmojiImages.points, height: EmojiImages.points)
        return ResultItem(
            id: emoji.usageID, title: emoji.name.prefix(1).uppercased() + emoji.name.dropFirst(), detail: nil,
            kind: "Emoji", icon: images[symbol].map { NSImage(cgImage: $0, size: size) },
            mainAction: Action(
                id: "paste", title: "Paste", symbol: "doc.on.clipboard", shortcut: Shortcut(key: "\r", modifiers: []),
                confirm: nil
            ) { [paste] in paste(symbol) },
            otherActions: [
                Action(
                    id: "copy", title: "Copy", symbol: "doc.on.doc", shortcut: Shortcut(key: "\r", modifiers: .command),
                    confirm: nil
                ) { [copy = self.copy] in copy(symbol) },
                Action(id: "copyName", title: "Copy Name", symbol: "doc.on.doc", shortcut: nil, confirm: nil) {
                    [copy = self.copy] in copy(emoji.name)
                },
                Action(
                    id: "pin", title: self.usage.favorites.contains(emoji.usageID) ? "Unpin" : "Pin", symbol: "pin",
                    shortcut: Shortcut(key: ".", modifiers: .command), confirm: nil, keepsOpen: true
                ) { [usage = self.usage] in usage.toggleFavorite(id: emoji.usageID) },
            ])
    }
}

/// Emoji drawn ahead of time, because drawing a page of new ones takes over 20 ms.
enum EmojiImages {
    static let points: CGFloat = 28

    /// Takes about a second for all of them, so not on the main thread.
    static func draw(_ symbols: [String]) -> [String: CGImage] {
        let pixels = Int(points) * 2
        // The glyphs are a quarter wider than the font size.
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, CGFloat(pixels) * 0.8, nil)
        // The order the screen uses, so that showing an image converts nothing.
        let format = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return [:] }
        var images: [String: CGImage] = [:]
        for symbol in symbols {
            autoreleasepool {
                guard let context = CGContext(
                    data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: format) else { return }
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: symbol, attributes: [.font: font]))
                let bounds = CTLineGetImageBounds(line, context)
                guard !bounds.isNull, !bounds.isEmpty else { return }
                context.textPosition = CGPoint(
                    x: CGFloat(pixels) / 2 - bounds.midX, y: CGFloat(pixels) / 2 - bounds.midY)
                CTLineDraw(line, context)
                images[symbol] = context.makeImage()
            }
        }
        return images
    }
}
