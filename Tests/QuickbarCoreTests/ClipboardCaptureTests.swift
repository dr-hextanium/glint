import AppKit
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import QuickbarCore

/// Everything that uses a pasteboard, one test at a time. All pasteboards of the Mac share one server, and tests
/// that ran at once hung while they waited for it.
@Suite(.serialized) enum PasteboardTests {}

/// A pasteboard of its own for one test. The real one is never touched.
final class TestPasteboard: @unchecked Sendable {
    let board = NSPasteboard.withUniqueName()

    deinit { board.releaseGlobally() }

    /// Replaces the content with one item for each argument.
    func copy(_ items: [NSPasteboard.PasteboardType: Data]...) {
        board.clearContents()
        board.writeObjects(items.map { types in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        })
    }

    func copy(_ text: String, and others: [NSPasteboard.PasteboardType: Data] = [:]) {
        copy(others.merging([.string: Data(text.utf8)]) { $1 })
    }

    func capture(from app: String? = nil, ignored: Set<String> = []) -> Capture? {
        QuickbarCore.capture(from: board, sourceBundleID: app, ignored: ignored)
    }
}

/// Gives its data only when asked.
final class LazyData: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    let provide: (NSPasteboardItem, NSPasteboard.PasteboardType) -> Void
    private(set) var asked: [NSPasteboard.PasteboardType] = []

    init(_ provide: @escaping (NSPasteboardItem, NSPasteboard.PasteboardType) -> Void) { self.provide = provide }

    func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType
    ) {
        asked.append(type)
        provide(item, type)
    }

    func copy(_ types: [NSPasteboard.PasteboardType], to board: NSPasteboard) {
        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: types)
        board.clearContents()
        board.writeObjects([item])
    }
}

extension NSPasteboard.PasteboardType {
    static let concealed = Self("org.nspasteboard.ConcealedType")
    static let jpeg = Self("public.jpeg")
}

func makeImage(_ width: Int, _ height: Int) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    return context.makeImage()!
}

func encode(_ images: [CGImage], as type: UTType, _ properties: [CFString: Any] = [:]) -> Data {
    let data = NSMutableData()
    let target = CGImageDestinationCreateWithData(data, type.identifier as CFString, images.count, nil)!
    for image in images { CGImageDestinationAddImage(target, image, properties as CFDictionary) }
    CGImageDestinationFinalize(target)
    return data as Data
}

extension PasteboardTests {
@Suite struct ClipboardCaptureTests {
    private let pasteboard = TestPasteboard()

    private func size(_ png: Data?) -> CGSize? {
        guard let png, let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return CGSize(width: image.width, height: image.height)
    }

    // MARK: Text

    @Test func plainText() throws {
        pasteboard.copy(" two\nlines ")
        let capture = try #require(pasteboard.capture(from: "test.app"))
        #expect(capture.kind == .text)
        #expect(capture.text == " two\nlines ")
        #expect(capture.richText == nil)
        #expect(capture.imagePNG == nil)
        #expect(capture.sourceBundleID == "test.app")
    }

    @Test func otherEncodingsAreText() throws {
        pasteboard.copy([.init("public.utf16-plain-text"): try #require("héllo".data(using: .utf16LittleEndian))])
        #expect(pasteboard.capture()?.text == "héllo")
    }

    @Test func otherEncodingsWithAByteOrderAreText() throws {
        pasteboard.copy([.init("public.utf16-external-plain-text"): try #require("héllo".data(using: .utf16))])
        #expect(pasteboard.capture()?.text == "héllo")
    }

    @Test func textOfSeveralItemsIsJoined() {
        pasteboard.copy([.string: Data("a".utf8), .html: Data("<b>a</b>".utf8)], [.string: Data("b".utf8)])
        let capture = pasteboard.capture()
        #expect(capture?.text == "a\nb")
        // It would be the first item's only.
        #expect(capture?.richText == nil)
    }

    @Test func richTextIsKept() {
        let rtf = Data(#"{\rtf1 \b hi}"#.utf8), html = Data("<b>hi</b>".utf8)
        pasteboard.copy("hi", and: [.html: html])
        #expect(pasteboard.capture()?.richText == html)
        pasteboard.copy("hi", and: [.html: html, .rtf: rtf])
        let capture = pasteboard.capture()
        #expect(capture?.kind == .text)
        #expect(capture?.text == "hi")
        #expect(capture?.richText == rtf)
        pasteboard.copy([.rtf: rtf])
        #expect(pasteboard.capture()?.text == "hi")
    }

    @Test func hugeRichTextIsDropped() {
        pasteboard.copy("hi", and: [.html: Data(repeating: 0x61, count: 10_000_001)])
        #expect(pasteboard.capture()?.text == "hi")
        #expect(pasteboard.capture()?.richText == nil)
    }

    @Test(arguments: ["", " \n\t\u{a0} "]) func blankTextIsNothing(text: String) {
        pasteboard.copy(text)
        #expect(pasteboard.capture() == nil)
    }

    @Test func emptyPasteboardIsNothing() {
        #expect(pasteboard.capture() == nil)
        pasteboard.board.clearContents()
        #expect(pasteboard.capture() == nil)
    }

    @Test func hugeTextIsNothing() {
        pasteboard.copy(String(repeating: "a", count: 10_000_000))
        #expect(pasteboard.capture()?.text.utf8.count == 10_000_000)
        pasteboard.copy(String(repeating: "a", count: 10_000_001))
        #expect(pasteboard.capture() == nil)
        let half = Data(repeating: 0x61, count: 5_000_001)
        pasteboard.copy([.string: half], [.string: half])
        #expect(pasteboard.capture() == nil)
    }

    // MARK: Links and colors

    @Test(arguments: ["https://github.com/a?b=c#d", " http://localhost:3000\n", "HTTPS://a.b"])
    func links(text: String) {
        pasteboard.copy(text, and: [.html: Data("<a>x</a>".utf8)])
        #expect(pasteboard.capture()?.kind == .link)
        #expect(pasteboard.capture()?.text == text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @Test(arguments: [
        "see https://a.b", "https://a.b and more", "https://a.b\nhttps://c.d", "https://", "https:a", "ftp://a.b",
        "mailto:a@b.c", "javascript:alert(1)", "github.com",
    ])
    func notLinks(text: String) {
        pasteboard.copy(text)
        #expect(pasteboard.capture()?.kind == .text)
        #expect(pasteboard.capture()?.text == text)
    }

    @Test func linkWithoutText() {
        pasteboard.copy([.URL: Data("https://a.b/c".utf8)])
        #expect(pasteboard.capture()?.kind == .link)
        #expect(pasteboard.capture()?.text == "https://a.b/c")
    }

    @Test(arguments: ["#f80", "#ff8800", "#FF8800cc", " #ff8800\n"]) func colors(text: String) {
        pasteboard.copy(text)
        #expect(pasteboard.capture()?.kind == .color)
        #expect(pasteboard.capture()?.text == text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @Test(arguments: ["#ff88", "#ff880", "ff8800", "#gg8800", "#ff8800 #ff8800", "#１２３", "#ff8800ccd"])
    func notColors(text: String) {
        pasteboard.copy(text)
        #expect(pasteboard.capture()?.kind == .text)
    }

    @Test(arguments: [
        (NSColor(srgbRed: 1, green: 0.5333, blue: 0, alpha: 1), "#ff8800"),
        (NSColor(srgbRed: 1, green: 0.5333, blue: 0, alpha: 0.5), "#ff880080"),
        (NSColor(displayP3Red: 1, green: 0, blue: 0, alpha: 1), "#ff0000"),
    ])
    func colorObjects(color: NSColor, text: String) {
        pasteboard.board.clearContents()
        pasteboard.board.writeObjects([color])
        #expect(pasteboard.capture()?.kind == .color)
        #expect(pasteboard.capture()?.text == text)
    }

    /// Decoding something that large would take long.
    @Test(arguments: [(1_000, ClipKind.color), (1_000_000, .text)])
    func hugeColorIsNotAColor(padding: Int, kind: ClipKind) throws {
        let archive = try NSKeyedArchiver.archivedData(withRootObject: NSColor.red, requiringSecureCoding: true)
        let list = try PropertyListSerialization.propertyList(from: archive, format: nil)
        var xml = try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
        let end = try #require(xml.range(of: Data("</plist>".utf8)))
        let comment = Data("<!--".utf8) + Data(repeating: 0x61, count: padding) + Data("-->".utf8)
        xml.insert(contentsOf: comment, at: end.lowerBound)
        pasteboard.copy("red", and: [.color: xml])
        #expect(pasteboard.capture()?.kind == kind)
    }

    @Test func hugeAddressIsNothing() {
        pasteboard.copy([.URL: Data("https://a.b/".utf8) + Data(repeating: 0x61, count: 10_000_000)])
        #expect(pasteboard.capture() == nil)
    }

    @Test func brokenColorIsNotAColor() {
        pasteboard.copy("red", and: [.color: Data("junk".utf8)])
        #expect(pasteboard.capture()?.kind == .text)
        pasteboard.board.clearContents()
        pasteboard.board.writeObjects([NSColor(srgbRed: .nan, green: .infinity, blue: 0, alpha: 1)])
        _ = pasteboard.capture()
    }

    // MARK: Files and images

    @Test func files() {
        pasteboard.board.clearContents()
        let paths = ["/tmp/a b.txt", "/tmp/é.png"]
        pasteboard.board.writeObjects(paths.map { URL(fileURLWithPath: $0) as NSURL })
        #expect(pasteboard.capture()?.kind == .file)
        #expect(pasteboard.capture()?.text == "/tmp/a b.txt\n/tmp/é.png")
    }

    /// Paths are stored one per line, so such a path would paste another file.
    @Test(arguments: ["\n", "\r", "\r\n", "\u{b}", "\u{c}", "\u{85}", "\u{2028}", "\u{2029}"])
    func filesWithALineBreakInThePathAreNothing(lineBreak: String) {
        let paths = ["/tmp/a.txt", "/tmp/report\(lineBreak)/Users/me/.ssh/id_rsa"]
        for paths in [paths, paths.reversed(), [paths[1]]] {
            pasteboard.board.clearContents()
            pasteboard.board.writeObjects(paths.map { URL(fileURLWithPath: $0) as NSURL })
            #expect(pasteboard.capture() == nil)
        }
        // Not saved as text either.
        pasteboard.copy("report", and: [.fileURL: Data(URL(fileURLWithPath: paths[1]).absoluteString.utf8)])
        #expect(pasteboard.capture() == nil)
    }

    @Test func aCopiedImageFileIsAFile() {
        pasteboard.copy("a.png", and: [
            .fileURL: Data("file:///tmp/a.png".utf8), .tiff: encode([makeImage(4, 4)], as: .tiff),
        ])
        #expect(pasteboard.capture()?.kind == .file)
        #expect(pasteboard.capture()?.text == "/tmp/a.png")
        #expect(pasteboard.capture()?.imagePNG == nil)
    }

    @Test func promisedFilesAreNotAskedFor() {
        let promise = LazyData { $0.setString("file:///tmp/a", forType: $1) }
        promise.copy([.init("com.apple.pasteboard.promised-file-url")], to: pasteboard.board)
        #expect(pasteboard.capture() == nil)
        #expect(promise.asked.isEmpty)
    }

    @Test func pngIsKeptAsItIs() {
        let png = encode([makeImage(30, 20)], as: .png)
        pasteboard.copy([.png: png, .tiff: encode([makeImage(4, 4)], as: .tiff)])
        let capture = pasteboard.capture()
        #expect(capture?.kind == .image)
        #expect(capture?.text == "")
        #expect(capture?.imagePNG == png)
    }

    @Test(arguments: [(NSPasteboard.PasteboardType.tiff, UTType.tiff), (.jpeg, .jpeg)])
    func otherImagesBecomePNG(type: NSPasteboard.PasteboardType, format: UTType) {
        pasteboard.copy([type: encode([makeImage(30, 20)], as: format)])
        #expect(pasteboard.capture()?.kind == .image)
        #expect(size(pasteboard.capture()?.imagePNG) == CGSize(width: 30, height: 20))
    }

    /// PNG viewers ignore the orientation, so it goes into the pixels.
    @Test func turnedImagesAreUpright() {
        pasteboard.copy([.jpeg: encode([makeImage(30, 20)], as: .jpeg, [kCGImagePropertyOrientation: 6])])
        #expect(size(pasteboard.capture()?.imagePNG) == CGSize(width: 20, height: 30))
    }

    /// A TIFF from a Retina app can hold a small version too.
    @Test func largestVersionIsKept() {
        pasteboard.copy([.tiff: encode([makeImage(10, 10), makeImage(20, 20)], as: .tiff)])
        #expect(size(pasteboard.capture()?.imagePNG) == CGSize(width: 20, height: 20))
    }

    @Test func resolutionIsKept() throws {
        let dpi: [CFString: Any] = [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144]
        pasteboard.copy([.tiff: encode([makeImage(20, 20)], as: .tiff, dpi)])
        let png = try #require(pasteboard.capture()?.imagePNG)
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        #expect((properties?[kCGImagePropertyDPIWidth] as? Double).map { Int($0.rounded()) } == 144)
    }

    @Test func hugeImagesAreNothing() {
        // Only the header says how large it is, so decoding it would fail anyway.
        var png = encode([makeImage(1, 1)], as: .png)
        func number(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        png.replaceSubrange(16..<24, with: number(10_001) + number(10_000))
        #expect(PasteboardImage.png(from: png) == nil)
        png.replaceSubrange(16..<24, with: number(.max) + number(.max))
        #expect(PasteboardImage.png(from: png) == nil)
        let small = encode([makeImage(1, 1)], as: .png)
        #expect(PasteboardImage.png(from: small + Data(count: 50_000_000 - small.count)) != nil)
        #expect(PasteboardImage.png(from: small + Data(count: 50_000_001 - small.count)) == nil)
    }

    @Test func brokenImagesAreNothing() {
        pasteboard.copy([.png: Data("junk".utf8)])
        #expect(pasteboard.capture() == nil)
        pasteboard.copy([.tiff: Data()])
        #expect(pasteboard.capture() == nil)
    }

    /// Spreadsheets add a picture of the cells.
    @Test func textWithAPictureOfItIsText() {
        let picture = encode([makeImage(4, 4)], as: .tiff)
        pasteboard.copy("1\t2", and: [.tiff: picture])
        #expect(pasteboard.capture()?.kind == .text)
        pasteboard.copy("https://a.b", and: [.tiff: picture, .rtf: Data(#"{\rtf1 x}"#.utf8)])
        #expect(pasteboard.capture()?.kind == .link)
    }

    /// Browsers add the image's address, or HTML with it.
    @Test func imageFromABrowserIsAnImage() {
        let picture = encode([makeImage(4, 4)], as: .png)
        pasteboard.copy([.png: picture, .html: Data("<img src='https://a.b/c.png'>".utf8)])
        #expect(pasteboard.capture()?.kind == .image)
        pasteboard.copy("https://a.b/c.png", and: [.png: picture, .html: Data("<img>".utf8)])
        #expect(pasteboard.capture()?.kind == .image)
    }

    // MARK: Threads

    /// Text fields use the same pasteboard on the main thread. `NSPasteboard` crashes when both do.
    @Test @MainActor func readingWhileTheMainThreadUsesIt() async {
        let reader = PasteboardReader(name: pasteboard.board.name)
        let isDone = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var texts: [String] = []
        DispatchQueue.global().async {
            for _ in 0..<200 {
                if let capture = reader.capture(source: nil, ignored: []) { texts.append(capture.text) }
            }
            isDone.signal()
        }
        var number = 0
        let isReading = { isDone.wait(timeout: .now()) == .timedOut }
        while isReading() {
            number += 1
            pasteboard.copy("text \(number)", and: [.html: Data("text \(number)".utf8)])
            _ = pasteboard.board.types
            _ = pasteboard.board.string(forType: .string)
            // Other tests need the main thread too.
            await Task.yield()
        }
        #expect(texts.allSatisfy { $0.hasPrefix("text ") })
        #expect(pasteboard.capture()?.text.hasPrefix("text ") == true)
    }

    // MARK: What must not be saved

    static let markers = ["ConcealedType", "TransientType", "AutoGeneratedType"]

    @Test(arguments: markers) func markedContentIsNotEvenRead(marker: String) {
        let type = NSPasteboard.PasteboardType("org.nspasteboard.\(marker)")
        pasteboard.copy("secret", and: [type: Data()])
        #expect(pasteboard.capture() == nil)
        pasteboard.copy([.string: Data("a".utf8)], [.string: Data("secret".utf8), type: Data()])
        #expect(pasteboard.capture() == nil)
        let secret = LazyData { $0.setString("secret", forType: $1) }
        secret.copy([.string, type], to: pasteboard.board)
        #expect(pasteboard.capture() == nil)
        #expect(secret.asked.isEmpty)
    }

    @Test func ignoredAppsAreNotEvenRead() {
        let secret = LazyData { $0.setString("secret", forType: $1) }
        secret.copy([.string], to: pasteboard.board)
        #expect(pasteboard.capture(from: "com.apple.Passwords", ignored: ["com.apple.Passwords"]) == nil)
        #expect(secret.asked.isEmpty)
        #expect(pasteboard.capture(from: "test.app", ignored: ["com.apple.Passwords"])?.text == "secret")
    }

    /// A reader that runs `body` in the middle of reading a text: before its data is read, or right after.
    private func reader(afterText: Bool, once: Bool = true, _ body: @escaping () -> Void) -> PasteboardReader {
        nonisolated(unsafe) var checks = 0
        nonisolated(unsafe) let body = body
        // It checks the time before it reads each type, so the second check comes after the text.
        return PasteboardReader(name: pasteboard.board.name, isLate: {
            checks += 1
            if checks == (afterText ? 2 : 1) || !once { body() }
            return false
        })
    }

    /// Adding a type does not change the change count.
    @Test(arguments: [true, false]) func markerAddedWhileReadingCounts(afterText: Bool) {
        let board = pasteboard.board
        pasteboard.copy("secret")
        let count = board.changeCount
        let reader = reader(afterText: afterText) { board.addTypes([.concealed], owner: nil) }
        #expect(reader.capture(source: nil, ignored: []) == nil)
        #expect(board.changeCount == count)
        #expect(board.types?.contains(.concealed) == true)
    }

    /// A view that is in use mostly does not show the new type, but not always.
    @Test func markerAddedAfterTheTextIsNeverMissed() {
        var missed = 0
        for _ in 0..<100 {
            let pasteboard = TestPasteboard()
            pasteboard.copy("secret")
            nonisolated(unsafe) var checks = 0
            let reader = PasteboardReader(name: pasteboard.board.name, isLate: {
                checks += 1
                if checks == 2 { pasteboard.board.addTypes([.concealed], owner: nil) }
                return false
            })
            if reader.capture(source: nil, ignored: []) != nil { missed += 1 }
        }
        #expect(missed == 0)
    }

    @Test(arguments: [true, false], [true, false]) func changeWhileReadingStartsOver(afterText: Bool, isSecret: Bool) {
        pasteboard.copy("old")
        let reader = reader(afterText: afterText) { [pasteboard] in
            pasteboard.copy("new", and: isSecret ? [.concealed: Data()] : [:])
            // macOS tells other views about it some milliseconds later. The monitor does not depend on that.
            Thread.sleep(forTimeInterval: 0.1)
        }
        #expect(reader.capture(source: nil, ignored: [])?.text == (isSecret ? nil : "new"))
    }

    @Test func givesUpOnAPasteboardThatKeepsChanging() {
        pasteboard.copy("old")
        let reader = reader(afterText: true, once: false) { [pasteboard] in
            pasteboard.copy("new")
            Thread.sleep(forTimeInterval: 0.1)
        }
        #expect(reader.capture(source: nil, ignored: []) == nil)
    }

    // MARK: Access

    @Test func onlyAlwaysAllowMeansReading() {
        #expect(PasteboardAccess(.alwaysAllow) == .allowed)
        #expect(PasteboardAccess(.default) == .notAskedYet)
        #expect(PasteboardAccess(.ask) == .asksEveryTime)
        #expect(PasteboardAccess(.alwaysDeny) == .denied)
    }

    @Test func nothingIsReadWithoutAccess() {
        let text = LazyData { $0.setString("a", forType: $1) }
        text.copy([.string], to: pasteboard.board)
        for access in [PasteboardAccess.notAskedYet, .asksEveryTime, .denied] {
            #expect(capture(from: pasteboard.board, sourceBundleID: nil, ignored: [], access: access) == nil)
        }
        #expect(text.asked.isEmpty)
    }

    /// Changing it makes the view outdated, and listing its items or types an error.
    @Test func failedListingCountsAsMarked() throws {
        pasteboard.copy("a")
        try PasteboardSnapshot.lock.withLock {
            let snapshot = try #require(PasteboardSnapshot(pasteboard.board.name))
            #expect(!snapshot.isMarked())
            pasteboard.copy("b")
            #expect(snapshot.isMarked())
            #expect(PasteboardSnapshot(pasteboard.board.name)?.isMarked() == false)
            pasteboard.board.clearContents()
            #expect(PasteboardSnapshot(pasteboard.board.name)?.isMarked() == false)
        }
    }

    @Test func declaredTypesWithoutDataAreEmpty() {
        pasteboard.board.declareTypes([.string, .html], owner: nil)
        guard case .empty = PasteboardReader(name: pasteboard.board.name).read(source: nil, ignored: []) else {
            Issue.record("not empty")
            return
        }
    }

    /// The time runs out while `lastType` is delivered.
    @Test(arguments: [NSPasteboard.PasteboardType.string, .rtf, .html]) func slowFormattingIsLeftOut(
        lastType: NSPasteboard.PasteboardType
    ) {
        nonisolated(unsafe) var isLate = false
        let types: [NSPasteboard.PasteboardType] = lastType == .html ? [.string, .html] : [.string, .rtf, .html]
        let slow = LazyData {
            $0.setString("hi", forType: $1)
            if $1 == lastType { isLate = true }
        }
        slow.copy(types, to: pasteboard.board)
        let outcome = PasteboardReader(name: pasteboard.board.name, isLate: { isLate }).read(source: "app", ignored: [])
        switch outcome {
        case .late: #expect(lastType == .string)
        case .read(let content):
            #expect(lastType != .string)
            #expect(content.text == "hi")
            #expect(content.richText == nil)
            #expect(content.source == "app")
        default: Issue.record("neither read nor late")
        }
        #expect(slow.asked == (lastType == .string ? [.string] : [.string, lastType]))
    }

    @Test func nothingIsReadAfterTheDeadline() {
        let slow = LazyData {
            Thread.sleep(forTimeInterval: 0.05)
            $0.setString(" ", forType: $1)
        }
        slow.copy([.string, .rtf], to: pasteboard.board)
        let end = SuspendingClock.now + .milliseconds(20)
        let reader = PasteboardReader(name: pasteboard.board.name, isLate: { SuspendingClock.now > end })
        guard case .late = reader.read(source: nil, ignored: []) else {
            Issue.record("not given up")
            return
        }
        #expect(slow.asked == [.string])
    }
}
}
