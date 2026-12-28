import AppKit
import CryptoKit
import QuickbarCore
import Testing
@testable import Quickbar

/// Where the pictures go. Without it, none are made.
private let pictureFolder = ProcessInfo.processInfo.environment["QUICKBAR_SCREENSHOTS"].flatMap {
    $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory)
}

private struct ThrowawayKeys: KeyProvider {
    func key() throws -> SymmetricKey? { nil }
    func create() throws -> SymmetricKey { SymmetricKey(size: .bits256) }
}

private final class Clock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 0)
}

/// Apps with the icons they come with, since macOS hands out tinted or dark ones when the owner of this Mac likes
/// those.
@MainActor private final class PlainIcons: ResultSource {
    private let apps: AppSource
    private let icons: [String: NSImage]

    init(_ apps: AppSource) throws {
        self.apps = apps
        icons = try Dictionary(uniqueKeysWithValues: apps.apps.map { app in
            let bundle = try #require(Bundle(url: app.url))
            let name = try #require(bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String)
            let icon = try #require(bundle.image(forResource: name), "No icon for \(app.name)")
            return (app.url.path, icon)
        })
    }

    func results(for query: String) -> [ResultItem] {
        apps.results(for: query).map { item in
            ResultItem(
                id: item.id, title: item.title, detail: item.detail, kind: item.kind, icon: icons[item.id],
                mainAction: item.mainAction, otherActions: Array(item.actions.dropFirst()))
        }
    }
}

/// Makes the pictures in the README from the real views, in a bar that never reaches the screen:
/// `QUICKBAR_SCREENSHOTS="$PWD/docs/images" swift test --disable-keychain --filter ScreenshotTests`
///
/// Everything in them is made up here. Only the icons of a few apps that come with macOS are read.
@MainActor @Suite(.serialized, .enabled(if: pictureFolder != nil)) struct ScreenshotTests {
    /// Some of what is in /System/Applications, so that nothing tells what is installed.
    private static let appNames = [
        ("Automator", "com.apple.Automator"), ("Books", "com.apple.iBooksX"), ("Calculator", "com.apple.calculator"),
        ("Calendar", "com.apple.iCal"), ("Chess", "com.apple.Chess"), ("Clock", "com.apple.clock"),
        ("Contacts", "com.apple.AddressBook"), ("Dictionary", "com.apple.Dictionary"),
        ("Font Book", "com.apple.FontBook"), ("Image Capture", "com.apple.Image_Capture"),
        ("Maps", "com.apple.Maps"), ("Notes", "com.apple.Notes"), ("Podcasts", "com.apple.podcasts"),
        ("Preview", "com.apple.Preview"), ("Reminders", "com.apple.reminders"), ("TextEdit", "com.apple.TextEdit"),
    ]

    private let usage = UsageStore(database: nil, now: { Date(timeIntervalSince1970: 1_800_000_000) })

    private func makeBar(
        _ sources: [any ResultSource] = [], grid: EmojiSource? = nil, calculator: CalculatorSource? = nil,
        clipboard: ClipboardPage? = nil, look: NSAppearance.Name = .darkAqua
    ) -> BarController {
        let bar = BarController(
            sources: sources, usage: usage, grid: grid, calculator: calculator, clipboard: clipboard,
            panel: OffscreenPanel())
        bar.panel.appearance = NSAppearance(named: look)
        bar.panel.orderFrontRegardless()
        bar.panel.makeFirstResponder(bar.panel.input)
        return bar
    }

    private func type(_ text: String, in bar: BarController) throws {
        let editor = try #require(bar.panel.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done())
    }

    // MARK: Pictures

    private func apps() throws -> PlainIcons {
        let source = AppSource(
            icons: IconCache(), usage: usage,
            actions: FinderActions(
                open: { _, _ in }, reveal: { _ in }, showInfo: { _, _ in }, isRunning: { _ in false },
                quit: { _ in false }, trash: { _, _ in }, copy: { _ in false }, openFolder: { _, _, _ in },
                ghostty: { nil }))
        source.apps = Self.appNames.map { name, id in
            AppEntry(url: URL(filePath: "/System/Applications/\(name).app"), name: name, bundleID: id)
        }
        // Used once, so it comes before Calculator.
        usage.recordUse(id: "/System/Applications/Calendar.app", query: "")
        return try PlainIcons(source)
    }

    @Test(arguments: [("apps.png", NSAppearance.Name.darkAqua), ("apps-light.png", .aqua)])
    func appResults(file: String, look: NSAppearance.Name) throws {
        let bar = makeBar([try apps()], look: look)
        try type("ca", in: bar)
        #expect(bar.items.prefix(2).map(\.title) == ["Calendar", "Calculator"])
        try save(bar, as: file)
    }

    @Test func actionPanel() throws {
        let bar = makeBar([try apps()])
        try type("c", in: bar)
        try bar.panel.press(40, "k", .command)
        #expect(bar.actions.isOpen)
        try save(bar, as: "actions.png")
    }

    @Test(arguments: [
        ("calculator.png", "5 km 300 m +", "5.3 km"), ("convert.png", "5pm london in tokyo", nil as String?),
        ("dates.png", "02/02/08 - today", nil),
    ])
    func answers(file: String, query: String, expected: String?) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "quickbar-tests-\(UUID().uuidString)")
        // Thursday, January 15, 2026 at 10:00 in Berlin.
        let engine = Calculator(
            rates: RateStore(cache: folder, fetch: { throw CancellationError() }),
            now: { Date(timeIntervalSince1970: 1_768_467_600) },
            timeZone: try #require(TimeZone(identifier: "Europe/Berlin")), locale: Locale(identifier: "en_US"))
        let calculator = CalculatorSource(answer: { engine.answer($0) }, paste: { _ in }, copy: { _ in })
        let bar = makeBar(calculator: calculator)
        try type(query, in: bar)
        try await until { !calculator.isPending }
        let answer = try #require(bar.items.first?.answer)
        if let expected { #expect(answer.display == expected) }
        try save(bar, as: file)
    }

    @Test func emojiGrid() async throws {
        let emoji = EmojiSource(usage: usage, paste: { _ in }, copy: { _ in })
        await emoji.load()
        let bar = makeBar(grid: emoji)
        try type(":cat", in: bar)
        #expect(bar.list.showsGrid)
        #expect(bar.items.allSatisfy { $0.icon != nil })
        try save(bar, as: "emoji.png")
    }

    @Test func clipboardHistory() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "quickbar-tests-\(UUID().uuidString)")
        let clock = Clock()
        let store = try ClipboardStore(directory: folder, keys: ThrowawayKeys(), now: { clock.now })
        let pasteboard = NSPasteboard.withUniqueName()
        defer {
            store.flush()
            pasteboard.releaseGlobally()
            try? FileManager.default.removeItem(at: folder)
        }
        func add(_ kind: ClipKind, _ text: String, from app: String, day: Int, _ hour: Int, _ minute: Int) throws {
            let time = DateComponents(year: 2026, month: 1, day: day, hour: hour, minute: minute)
            clock.now = try #require(Calendar.current.date(from: time))
            store.add(Capture(
                kind: kind, text: text, richText: nil, imagePNG: kind == .image ? try landscape() : nil,
                sourceBundleID: app))
        }
        try add(.text, "Meeting room: second floor", from: "Notes", day: 13, 15, 30)
        store.setPinned(try #require(store.search("", kind: nil).first).id, true)
        try add(.color, "#3FA7D6", from: "Preview", day: 14, 11, 2)
        try add(.color, "#FF7A59", from: "Preview", day: 14, 11, 8)
        try add(.file, "/Projects/Garden/Garden plan.pdf", from: "Finder", day: 14, 16, 45)
        try add(.text, "Oat milk, lemons, basil, bread", from: "Reminders", day: 14, 18, 20)
        try add(.text, "let total = prices.reduce(0, +)", from: "TextEdit", day: 15, 9, 12)
        try add(.link, "https://example.com/lemon-pasta", from: "Safari", day: 15, 9, 31)
        try add(.text, "Dinner on Friday at 19:00?", from: "Notes", day: 15, 9, 40)
        try add(.image, "", from: "Preview", day: 15, 9, 52)

        let stub = PasteStub()
        let page = ClipboardPage(
            state: { .on(store, .allowed) },
            paster: Paster(pasteboard: pasteboard, system: stub.system, ignoreNextChange: {}, hide: {}),
            system: ClipboardSystem(
                open: { _, _ in }, reveal: { _ in }, openSettings: {}, askForAccess: { false }, appName: { $0 },
                downloads: folder),
            isRecording: { false }, now: { clock.now })
        // The system's icon could be the one of an app that is installed here.
        let row = page.view.row
        let document = Self.documentIcon()
        page.view.row = { index in
            guard case .item(let title, _)? = row(index), title.hasSuffix(".pdf") else { return row(index) }
            return .item(title: title, icon: document)
        }
        let bar = makeBar(clipboard: page)
        bar.openClipboard(returnsToBar: false)
        try await until { page.view.image != nil && page.thumbnailCount == 1 }
        #expect(page.items.count == 9)
        try save(bar, as: "clipboard.png")
        bar.panel.hide()
    }

    // MARK: Drawn in code

    private func bitmap(_ size: NSSize, scale: CGFloat) throws -> NSBitmapImageRep {
        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)?.retagging(with: .sRGB))
        image.size = size
        return image
    }

    private func draw(in image: NSBitmapImageRep, _ content: () -> Void) throws {
        let context = try #require(NSGraphicsContext(bitmapImageRep: image))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        content()
    }

    /// Hills under an evening sun.
    private func landscape() throws -> Data {
        let size = NSSize(width: 1200, height: 750)
        let image = try bitmap(size, scale: 1)
        func color(_ hex: String) -> NSColor { ClipboardPage.color(hex) ?? .black }
        func hill(_ hex: String, _ base: CGFloat, _ height: CGFloat, _ waves: CGFloat, _ shift: CGFloat) {
            let path = NSBezierPath()
            path.move(to: .zero)
            for x in stride(from: 0, through: size.width, by: 4) {
                path.line(to: NSPoint(x: x, y: base + height * sin(x / size.width * waves * .pi + shift)))
            }
            path.line(to: NSPoint(x: size.width, y: 0))
            color(hex).setFill()
            path.fill()
        }
        try draw(in: image) {
            // In stripes, because the noise in an `NSGradient` makes the file three times as large.
            let sky = NSGradient(colors: [color("#FFC27A"), color("#F2797B"), color("#5B4B8A")])
            for y in stride(from: 0, to: size.height, by: 3) {
                sky?.interpolatedColor(atLocation: y / size.height).setFill()
                NSRect(x: 0, y: y, width: size.width, height: 3).fill()
            }
            color("#FFE9B8").setFill()
            NSBezierPath(ovalIn: NSRect(x: 760, y: 330, width: 150, height: 150)).fill()
            hill("#8A4F7D", 300, 60, 2.6, 0.4)
            hill("#5A3A6B", 210, 55, 3.4, 2.2)
            hill("#2E2348", 110, 45, 2.2, 4.4)
        }
        return try #require(image.representation(using: .png, properties: [:]))
    }

    /// A sheet of paper with a folded corner.
    private static func documentIcon() -> NSImage {
        NSImage(size: NSSize(width: 20, height: 20), flipped: false) { _ in
            let sheet = NSBezierPath()
            sheet.move(to: NSPoint(x: 4, y: 1))
            for point in [(16, 1), (16, 14), (11, 19), (4, 19)] { sheet.line(to: NSPoint(x: point.0, y: point.1)) }
            sheet.close()
            NSColor(white: 0.96, alpha: 1).setFill()
            sheet.fill()
            let fold = NSBezierPath()
            fold.move(to: NSPoint(x: 11, y: 19))
            for point in [(11, 14), (16, 14)] { fold.line(to: NSPoint(x: point.0, y: point.1)) }
            fold.close()
            NSColor(white: 0.72, alpha: 1).setFill()
            fold.fill()
            NSColor(srgbRed: 0.87, green: 0.25, blue: 0.22, alpha: 1).setFill()
            NSRect(x: 6, y: 4, width: 8, height: 4).fill()
            return true
        }
    }

    // MARK: Saving

    /// Draws the bar as it looks on a page: the system draws its background, shadow and text cursor only on a screen,
    /// so plain ones stand in for them.
    private func save(_ bar: BarController, as name: String) throws {
        let folder = try #require(pictureFolder)
        let panel = bar.panel
        let content = try #require(panel.contentView)
        content.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        // One by one, because the view behind them would paint a flat grey instead of its blur.
        let parts = try content.subviews.filter { !$0.isHidden }.map { view in
            let image = try bitmap(view.bounds.size, scale: 2)
            view.cacheDisplay(in: view.bounds, to: image)
            return (image, view.frame)
        }

        let isDark = panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let (side, top, bottom): (CGFloat, CGFloat, CGFloat) = (36, 24, 48)
        let frame = NSRect(origin: NSPoint(x: side, y: bottom), size: content.bounds.size)
        let picture = try bitmap(
            NSSize(width: frame.width + 2 * side, height: frame.height + top + bottom), scale: 2)
        let shape = NSBezierPath(roundedRect: frame, xRadius: 14, yRadius: 14)
        let cursor = try cursorFrame(in: panel).offsetBy(dx: frame.minX, dy: frame.minY)
        try draw(in: picture) {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = .black.withAlphaComponent(isDark ? 0.4 : 0.25)
            shadow.shadowBlurRadius = 28
            shadow.shadowOffset = NSSize(width: 0, height: -10)
            shadow.set()
            (isDark ? NSColor(srgbRed: 0.155, green: 0.155, blue: 0.165, alpha: 1)
                : NSColor(srgbRed: 0.965, green: 0.965, blue: 0.97, alpha: 1)).setFill()
            shape.fill()
            NSGraphicsContext.restoreGraphicsState()

            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            for (image, place) in parts {
                image.draw(
                    in: place.offsetBy(dx: frame.minX, dy: frame.minY), from: .zero, operation: .sourceOver,
                    fraction: 1, respectFlipped: true, hints: nil)
            }
            NSColor(srgbRed: 0.04, green: 0.52, blue: 1, alpha: 1).setFill()
            NSBezierPath(roundedRect: cursor, xRadius: 1, yRadius: 1).fill()
            NSGraphicsContext.restoreGraphicsState()

            NSColor(white: isDark ? 1 : 0, alpha: isDark ? 0.16 : 0.12).setStroke()
            let edge = NSBezierPath(roundedRect: frame.insetBy(dx: 0.25, dy: 0.25), xRadius: 13.75, yRadius: 13.75)
            edge.lineWidth = 0.5
            edge.stroke()
        }
        let data = try #require(picture.representation(using: .png, properties: [:]))
        #expect(data.count < 250_000, "\(name) is too large")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appending(path: name))
    }

    /// In the panel. Where the next letter goes.
    private func cursorFrame(in panel: BarPanel) throws -> NSRect {
        let editor = try #require(panel.firstResponder as? NSTextView)
        let place = editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil)
        let frame = panel.convertFromScreen(place)
        // Not on top of the first letter of a placeholder.
        let x = frame.minX - (editor.string.isEmpty ? 1.5 : 0)
        return NSRect(x: x, y: frame.minY, width: 2, height: frame.height)
    }
}
