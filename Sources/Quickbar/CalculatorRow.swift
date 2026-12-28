import AppKit
import QuickbarCore

/// Answers the query in the background, one at a time. `BarController` puts the answer among its results.
@MainActor final class CalculatorSource {
    /// Runs when the current query has its answer, or has none.
    var onAnswer: () -> Void = {}
    /// The last answer. While `isPending` it belongs to an older query, and is only there to look at.
    private(set) var item: ResultItem?
    /// Until the current query is computed.
    private(set) var isPending = false

    private let answer: @Sendable (String) -> Answer?
    private let paste: @MainActor (String) -> Void
    private let copy: @MainActor (String) -> Void
    private let queue = DispatchQueue(label: "page.abrar.quickbar.calculator", qos: .userInitiated)
    private var query = ""
    private var isComputing = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private let icon = NSImage(systemSymbolName: "equal.square", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 20, weight: .regular))

    init(
        answer: @escaping @Sendable (String) -> Answer?, paste: @escaping @MainActor (String) -> Void,
        copy: @escaping @MainActor (String) -> Void
    ) {
        self.answer = answer
        self.paste = paste
        self.copy = copy
    }

    /// Replaces the query before it, even one that still waits for its turn.
    func ask(_ query: String) {
        self.query = query
        isPending = !query.hasPrefix(":") && !query.allSatisfy(\.isWhitespace)
        guard isPending else {
            item = nil
            return resumeAll()
        }
        if !isComputing { compute() }
    }

    /// Returns once nothing is pending, or after `limit`.
    func finish(within limit: Duration) async {
        guard isPending else { return }
        let id = UUID()
        await withCheckedContinuation { waiter in
            waiters[id] = waiter
            Task {
                try? await Task.sleep(for: limit)
                waiters.removeValue(forKey: id)?.resume()
            }
        }
    }

    private func compute() {
        isComputing = true
        queue.async { [query, answer] in
            let result = answer(query)
            Task { @MainActor in self.computed(result, for: query) }
        }
    }

    private func computed(_ answer: Answer?, for query: String) {
        isComputing = false
        guard isPending else { return }
        // Everything typed in between is skipped.
        guard query == self.query else { return compute() }
        isPending = false
        let hadItem = item != nil
        item = answer.map(makeItem)
        if hadItem || item != nil { onAnswer() }
        resumeAll()
    }

    private func resumeAll() {
        let all = waiters.values
        waiters = [:]
        for waiter in all { waiter.resume() }
    }

    private func makeItem(_ answer: Answer) -> ResultItem {
        ResultItem(
            id: "calculator", title: answer.readAs, detail: answer.note, kind: "Calculator", icon: icon,
            answer: answer,
            mainAction: Action(
                id: "copy", title: "Copy Answer", symbol: "doc.on.doc", shortcut: Shortcut(key: "\r", modifiers: []),
                confirm: nil
            ) { [copy] in copy(answer.display) },
            otherActions: [
                Action(
                    id: "paste", title: "Paste Answer", symbol: "doc.on.clipboard",
                    shortcut: Shortcut(key: "\r", modifiers: .command), confirm: nil
                ) { [paste = self.paste] in paste(answer.display) },
                Action(
                    id: "copyPlain", title: "Copy Unformatted Number", symbol: "number", shortcut: nil, confirm: nil
                ) { [copy = self.copy] in copy(answer.plain) },
                Action(
                    id: "copyBoth", title: "Copy Question and Answer", symbol: "equal", shortcut: nil, confirm: nil
                ) { [copy = self.copy] in copy("\(answer.readAs) = \(answer.display)") },
            ])
    }

    /// Where the answer goes: on top, but below the apps that the query names or begins.
    static func place(in items: [ResultItem], for query: String) -> Int {
        let last = items.lastIndex { $0.kind == "Application" && isStrong($0, for: query) }
        return last.map { $0 + 1 } ?? 0
    }

    static func isStrong(_ item: ResultItem, for query: String) -> Bool {
        // Most names begin with another letter, and preparing hundreds of them takes over a millisecond.
        if let a = item.title.utf8.first, let b = query.utf8.first, isPlain(a), isPlain(b), a | 0x20 != b | 0x20 {
            return false
        }
        return match(query, SearchKey(item.title)).map { $0 >= .prefix } ?? false
    }

    /// ASCII letters and digits, which matching changes only in case.
    private static func isPlain(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x61...0x7A).contains(byte | 0x20) && byte < 0x80
    }
}

/// Keeps the rates current. `RateStore` downloads at most once a day, but would retry a failure sooner than this.
@MainActor final class RateRefresher {
    private static let retryDelay: TimeInterval = 3600

    private let rates: RateStore
    private let now: @Sendable () -> Date
    private var lastTry: Date?

    init(_ rates: RateStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.rates = rates
        self.now = now
    }

    func refresh() async {
        // A time in the future means that the clock was wrong.
        if let lastTry, (0..<Self.retryDelay).contains(now().timeIntervalSince(lastTry)) { return }
        lastTry = now()
        await rates.refreshIfNeeded()
        lastTry = now()
    }
}

/// How the input was read and the kind on the left, the answer and its note on the right. Drawn like `RowText`.
final class AnswerText: NSView {
    static let rowHeight: CGFloat = 64

    private var answer: Answer?
    private var strings: [NSAttributedString] = []

    /// Blends with the bar's background like a label does.
    override var allowsVibrancy: Bool { true }

    func show(_ answer: Answer, kind: String) {
        guard self.answer != answer else { return }
        self.answer = answer
        let small = NSFont.systemFont(ofSize: 13)
        strings = [
            RowText.string(answer.readAs, .systemFont(ofSize: 15, weight: .medium), .labelColor),
            RowText.string(answer.display, .systemFont(ofSize: 24, weight: .medium), .labelColor),
            RowText.string(answer.note ?? "", small, .secondaryLabelColor),
            RowText.string(kind, small, .secondaryLabelColor),
        ]
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(strings.map(\.string).filter { !$0.isEmpty }.joined(separator: ", "))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        for (index, (string, frame)) in zip(strings, frames()).enumerated() where frame.width > 0 {
            func draw() { string.draw(with: frame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]) }
            // The first two are not grey.
            if index < 2, let row = superview as? RowView { row.drawLabel(draw) } else { draw() }
        }
    }

    /// Where `readAs`, `display`, `note` and the kind go. The answer gets up to two thirds of the width.
    func frames() -> [NSRect] {
        guard strings.count == 4 else { return [] }
        let sizes = strings.map { string -> NSSize in
            let size = string.length == 0 ? .zero : string.size()
            return NSSize(width: ceil(size.width), height: ceil(size.height))
        }
        /// Two lines, one below the other, in the middle of the row.
        func column(_ top: Int, _ bottom: Int, room: CGFloat, onRight: Bool) -> [NSRect] {
            var y = ((bounds.height - sizes[top].height - sizes[bottom].height) / 2).rounded(.down)
            // The view is not flipped, so the lower line comes first.
            return [bottom, top].map { index in
                let width = min(sizes[index].width, max(0, room))
                defer { y += sizes[index].height }
                return NSRect(x: onRight ? bounds.width - width : 0, y: y, width: width, height: sizes[index].height)
            }.reversed()
        }
        let right = column(1, 2, room: (bounds.width * 2 / 3).rounded(.down), onRight: true)
        let widest = right.map(\.width).max() ?? 0
        let left = column(0, 3, room: bounds.width - widest - 16, onRight: false)
        return [left[0], right[0], right[1], left[1]]
    }
}
