import AppKit
import Testing
@testable import Quickbar

@MainActor @Suite struct TextPreviewTests {
    private struct Line: Equatable, CustomStringConvertible {
        let (x, y, width): (Int, Int, Int)
        let characters: Int
        var description: String { "\(characters) at \(x), \(y), \(width) wide" }

        init(x: CGFloat, y: CGFloat, width: CGFloat, characters: Int) {
            (self.x, self.y, self.width) = (Int(x.rounded()), Int(y.rounded()), Int(width.rounded()))
            self.characters = characters
        }
    }

    private let window = OffscreenPanel()
    private let preview = TextPreview()
    private let scroll: NSScrollView

    init() {
        scroll = preview.makeScrollView()
        window.contentView?.addSubview(scroll)
        scroll.frame = NSRect(x: 0, y: 0, width: 459, height: 300)
    }

    private var lines: [Line] {
        preview.lines.map { Line(x: $0.x, y: $0.y, width: $0.width, characters: $0.characters) }
    }

    /// The same text as AppKit lays it out, which is how the preview looked at first.
    private func systemLines(_ text: String) throws -> [Line] {
        let scroll = NSTextView.scrollableTextView()
        let view = try #require(scroll.documentView as? NSTextView)
        view.isEditable = false
        view.isRichText = false
        view.font = .systemFont(ofSize: 13)
        view.textContainerInset = NSSize(width: 10, height: 12)
        scroll.scrollerStyle = .overlay
        scroll.frame = NSRect(x: 0, y: 0, width: 459, height: 300)
        view.string = text
        let layout = try #require(view.textLayoutManager)
        var found: [Line] = []
        layout.enumerateTextLayoutFragments(
            from: layout.documentRange.location, options: [.ensuresLayout, .ensuresExtraLineFragment]
        ) { part in
            for line in part.textLineFragments {
                let (frame, bounds) = (part.layoutFragmentFrame, line.typographicBounds)
                found.append(Line(
                    x: 10 + frame.minX + bounds.minX, y: 12 + frame.minY + bounds.minY, width: bounds.width,
                    characters: line.characterRange.length))
            }
            return true
        }
        return found
    }

    @Test(arguments: [
        "one line",
        "Plain words that go on for quite a while, so that the line has to be broken at some point, twice at least, "
            + "I would think, or even three times if the words are long enough for it.",
        "a\n\nb\n", "a\r\nb\rc\u{2028}d\u{2029}e", "\n",
        "tabs\tand\ttabs\n\tindented\n\t\t\t\tdeeper",
        "emoji 😀 here 👨‍👩‍👧‍👦\nnext", "漢字かな交じり文\nnext", String(repeating: "漢字かな交じり文、", count: 12),
        "שלום עולם hello\nmixed שלום", "العربية نص طويل", "123 שלום", "שלום\t\nx", "ไทยภาษา\nx", "हिन्दी\nx",
        String(repeating: "unspaced", count: 30), "https://example.com/" + String(repeating: "path/to-it?a=b&", count: 12),
    ])
    func breaksLinesAsTheSystemDoes(_ text: String) throws {
        preview.show(text)
        let expected = try systemLines(text)
        #expect(lines == expected)
    }

    /// A copied table row with an empty last cell. The word stays in view.
    @Test func aTabAtTheEndOfTextFromTheRightHasRoom() throws {
        preview.show("שלום\t")
        let line = try #require(preview.lines.first)
        #expect(line.x + line.width <= 449)
    }

    @Test func partsGiveTheSameLinesAsTheWhole() {
        let text = "Some words, enough for a line or two, that end in the middle of a wo" + "rd.\nThen\n\nmore\n"
        let long = String(repeating: text, count: 8)
        preview.show(long)
        let whole = lines
        for size in [1, 7, 60, 500] {
            var rest = Substring(long)
            preview.show(String(rest.prefix(size)))
            rest = rest.dropFirst(size)
            while !rest.isEmpty {
                preview.append(String(rest.prefix(size)))
                rest = rest.dropFirst(size)
            }
            #expect(lines == whole)
            #expect(preview.text == long)
        }
    }

    @Test func isAsHighAsItsLines() {
        preview.show("short")
        useOverlayScroller()
        #expect(preview.frame.size == NSSize(width: 459, height: 40))
        preview.show(String(repeating: "x\n", count: 99))
        #expect(preview.frame.height == 1624)
        preview.show("")
        #expect(preview.lines.isEmpty)
        #expect(preview.text.isEmpty)
    }

    /// The rest of a long text is not drawn, or it would need a picture as high as the text.
    @Test func onlyWhatIsInViewIsDrawn() throws {
        useOverlayScroller()
        preview.show(String(repeating: "x\n", count: 500))
        let canvas = try #require(preview.subviews.first)
        #expect(canvas.frame == NSRect(x: 0, y: 0, width: 459, height: 300))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 1000))
        #expect(canvas.frame == NSRect(x: 0, y: 1000, width: 459, height: 300))
        // A shorter text must not leave the view below its end.
        preview.show("short")
        #expect(scroll.contentView.bounds.minY == 0)
        #expect(canvas.frame.minY == 0)
    }

    /// With a mouse, the system may show scrollers that take room.
    @Test func linesBreakAnewWhenTheScrollerTakesRoom() {
        useOverlayScroller()
        let line = "Words that go on for a while, until they are as wide as what there is to see here"
        preview.show(line)
        let wide = lines
        scroll.scrollerStyle = .legacy
        preview.show(String(repeating: line + "\n", count: 60))
        let room = scroll.contentView.bounds.width
        #expect(room < 459)
        #expect(preview.frame.width == room)
        #expect(lines.allSatisfy { CGFloat($0.x + $0.width) <= room - 15 + 4 })
        #expect(preview.frame.height == CGFloat(24 + lines.count * 16))
        preview.show(line)
        #expect(lines == wide)
    }

    @Test func showsTheLinesWhereItIsScrolledTo() throws {
        preview.show(String(repeating: "\n", count: 100) + "words")
        #expect(try inkedRows().isEmpty)
        preview.scroll(NSPoint(x: 0, y: 12 + 100 * 16 - 32))
        let rows = try inkedRows()
        #expect(rows.count > 5)
        // The last line, two lines below the top or as far down as it can scroll.
        let top = 12 + 100 * 16 - Int(scroll.contentView.bounds.minY)
        #expect(rows.allSatisfy { (top..<top + 16).contains($0) })
    }

    @Test func voiceOverReadsAllOfIt() {
        preview.show("first\n")
        preview.append("second")
        #expect(preview.isAccessibilityElement())
        #expect(preview.accessibilityRole() == .staticText)
        #expect(preview.accessibilityValue() as? String == "first\nsecond")
    }

    /// The system sets its own style some time after the start.
    private func useOverlayScroller() {
        scroll.scrollerStyle = .overlay
        scroll.tile()
    }

    /// Points from the top of the view in which something is drawn.
    private func inkedRows() throws -> [Int] {
        let canvas = try #require(preview.subviews.first)
        let image = try #require(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
        canvas.cacheDisplay(in: canvas.bounds, to: image)
        let scale = CGFloat(image.pixelsHigh) / canvas.bounds.height
        let inked = (0..<image.pixelsHigh).filter { y in
            (0..<image.pixelsWide / 4).contains { (image.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.2 }
        }
        return Set(inked.map { Int(CGFloat($0) / scale) }).sorted()
    }
}
