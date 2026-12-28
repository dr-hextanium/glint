import AppKit
import QuickbarCore

/// What the clipboard history shows and does: search, selection, details and actions. `BarController` passes it
/// the keyboard, `ClipboardView` draws it.
@MainActor final class ClipboardPage {
    /// The ID of `filterItem`.
    static let filterID = "clipboard-filter"
    /// Of the longer side. The preview is up to 430 points wide, on a screen with two pixels per point.
    static let previewPixels = 900
    private static let previewCharacters = 20_000
    private static let imageTextCharacters = 300
    private static let thumbnailPixels = 40
    /// Longer text is counted in the background.
    private static let countedAtOnce = 20_000

    let view = ClipboardView()
    /// What is listed, in this order.
    private(set) var items: [ClipboardItem] = []

    /// The app to paste into.
    var previousApp: () -> NSRunningApplication? = { nil }
    /// The history or something about it changed, so `refresh` has something to do.
    var onChange: () -> Void = {}
    /// Gets a message to show, for which the bar opens again if needed.
    var onMessage: (String) -> Void = { _ in }

    private enum Row {
        case access, pinned
        case day(Date)
        /// An index in `items`.
        case item(Int)
    }

    private enum Selection: Equatable {
        case access
        case item(Int64)
    }

    /// A picture in the list or the preview that has to be loaded.
    private enum Picture: Hashable {
        case thumbnail(String)
        case type(String)
    }

    /// Which `state` the rows were made from.
    private enum Shown: Equatable {
        case starting, off, on(PasteboardAccess)

        init(_ state: ClipboardState) {
            self = switch state {
            case .starting: .starting
            case .off: .off
            case .on(_, let access): .on(access)
            }
        }
    }

    /// Whether a copy is still on its way into the store.
    let isRecording: () -> Bool
    /// True once the owner typed or moved the selection. Until then it stays on the last copy.
    private(set) var isChosen = false

    private let state: () -> ClipboardState
    private let paster: Paster
    private let system: ClipboardSystem
    private let now: () -> Date

    private var query = ""
    private var kind: ClipKind?
    private var rows: [Row] = []
    private var shown = Shown.starting
    private var selection: Selection?
    private var selectedRow: Int?
    private var isOpen = false
    private var saidReset = false
    private var isWarmingUp = false

    private var following: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    /// Last asked for last. Those are loaded first, since they are in view.
    private var wanted: [Picture] = []
    /// Nil for what could not be loaded.
    private var pictures: [Picture: NSImage?] = [:]
    private var swatches: [String: NSImage] = [:]

    private var previewLoading: Task<Void, Never>?
    private var previewFile: String?
    private var previewImage: NSImage?
    private var previewFailed = false

    private var appNames: [String: String] = [:]
    private var askedNames: Set<String> = []
    private var counts: [Int64: (characters: Int, words: Int)] = [:]
    private var counting: Set<Int64> = []

    init(
        state: @escaping () -> ClipboardState, paster: Paster, system: ClipboardSystem,
        isRecording: @escaping () -> Bool, now: @escaping () -> Date
    ) {
        self.state = state
        self.paster = paster
        self.system = system
        self.isRecording = isRecording
        self.now = now
        view.row = { [weak self] in self?.row($0) }
        view.title = { [weak self] in self?.title(ofRow: $0) }
    }

    private var store: ClipboardStore? {
        if case .on(let store, _) = state() { store } else { nil }
    }

    // MARK: Opening

    /// Starts with everything listed and the last copy selected.
    func open() {
        isOpen = true
        (query, kind, isChosen) = ("", nil, false)
        // Of an item with this ID in an earlier view. Removing one frees its text.
        if counts.count > 100 { counts = [:] }
        reload(keepsSelection: false)
        follow()
    }

    /// Keeps nothing of what was shown, since the owner may delete it later.
    func close() {
        isOpen = false
        following?.cancel()
        loading?.cancel()
        loading = nil
        wanted = []
        previewLoading?.cancel()
        (previewFile, previewImage, previewFailed) = (nil, nil, false)
        (items, rows, selection, selectedRow, query) = ([], [], nil, nil, "")
        (pictures, swatches) = ([:], [:])
        view.clear()
    }

    func search(_ text: String) {
        query = text
        isChosen = !text.isEmpty
        reload(keepsSelection: false)
    }

    func refresh() {
        reload(keepsSelection: true)
        forgetRemoved()
    }

    /// Keeps the selection where it is when something new is copied.
    func choose() { isChosen = true }

    /// Why nothing was pasted, if macOS's question hid that. Not nil once.
    func takePasteNotice() -> String? { paster.takeNotice() }

    /// What happened to an unreadable history. Not nil once.
    func takeNotice() -> String? {
        guard !saidReset, let store, store.historyWasReset else { return nil }
        saidReset = true
        return "Clipboard history could not be read and was started over. The old copy is kept for 7 days."
    }

    /// Fills the view so that `draw` draws all of it.
    func warmUp(_ draw: () -> Void) {
        isWarmingUp = true
        view.showRows(ClipboardView.maxRows, note: nil)
        view.show(.text("Quickbar"), fromTop: true)
        view.show(details: Array(repeating: ("Quickbar", "Quickbar"), count: 7))
        view.show(message: "Quickbar", action: "Quickbar")
        draw()
        isWarmingUp = false
    }

    /// The store does not report changes, so this compares while the view is open. In the background, because it
    /// reads the whole history.
    private func follow() {
        following?.cancel()
        following = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, !Task.isCancelled else { return }
                if await hasChanged(), !Task.isCancelled { onChange() }
            }
        }
    }

    private func hasChanged() async -> Bool {
        let state = state()
        guard Shown(state) == shown else { return true }
        guard case .on(let store, _) = state else { return false }
        let (query, kind, items) = (query, kind, items)
        let differs = await ClipboardWork.run {
            !store.search(query, kind: kind).elementsEqual(items) {
                $0.id == $1.id && $0.lastCopied == $1.lastCopied && $0.copyCount == $1.copyCount
                    && $0.pinned == $1.pinned && $0.imageText == $1.imageText
            }
        }
        // Otherwise the list was made anew meanwhile.
        return differs && query == self.query && kind == self.kind
    }

    /// Drops the pictures of items that are no longer in the store.
    private func forgetRemoved() {
        guard !pictures.isEmpty || !swatches.isEmpty || !wanted.isEmpty else { return }
        let isAll = query.isEmpty && kind == nil
        let all = isAll ? items : store?.search("", kind: nil) ?? []
        let files = Set(all.compactMap(\.imageFile))
        func isKept(_ picture: Picture) -> Bool {
            if case .thumbnail(let file) = picture { files.contains(file) } else { true }
        }
        pictures = pictures.filter { isKept($0.key) }
        wanted.removeAll { !isKept($0) }
        if !swatches.isEmpty {
            let colors = Set(all.lazy.filter { $0.kind == .color }.map(\.text))
            swatches = swatches.filter { colors.contains($0.key) }
        }
    }

    // MARK: Rows

    /// - Parameter keepsSelection: For another look at the same list. The selected item stays, or the last copy
    ///   is selected if the owner has not chosen one.
    private func reload(keepsSelection: Bool) {
        let state = state()
        let (oldItem, oldRow, oldSelection) = (selectedIndex, selectedRow, selection)
        shown = Shown(state)
        rows = []
        items = []
        var note: String?
        switch state {
        case .starting: note = "Clipboard history is starting..."
        case .off(let error): note = "Clipboard history is off. " + Self.reason(error)
        case .on(let store, let access):
            items = store.search(query, kind: kind)
            if access != .allowed, query.isEmpty { rows.append(.access) }
            addRows()
            if rows.isEmpty { note = query.isEmpty && kind == nil ? "Nothing copied yet." : "No matches." }
        }
        selectedRow = (keepsSelection && isChosen ? rowToKeep(oldItem) : nil) ?? firstRow
        selection = selectedRow.flatMap(selection)
        let stays = keepsSelection && (isChosen || selection == oldSelection)
        view.showRows(rows.count, note: note)
        view.select(selectedRow, scroll: !stays || selectedRow != oldRow)
        if !stays, selectedRow == rows.indices.first(where: { !isHeader($0) }) {
            view.table.scrollRowToVisible(0)
        }
        showSelected(fromTop: !stays)
        showFilter()
    }

    /// The calendar is asked once a day, not once an item.
    private func addRows() {
        var rows = rows
        rows.reserveCapacity(items.count + 100)
        var day: DateInterval?
        var hasPinned = false
        // By index, because copying each item takes most of the time.
        for index in items.indices {
            if items[index].pinned {
                if !hasPinned { rows.append(.pinned) }
                hasPinned = true
            } else {
                let copied = items[index].lastCopied
                let isSameDay = if let day { copied >= day.start && copied < day.end } else { false }
                if !isSameDay {
                    day = Calendar.current.dateInterval(of: .day, for: copied)
                    rows.append(.day(copied))
                }
            }
            rows.append(.item(index))
        }
        self.rows = rows
    }

    private static func reason(_ error: any Error) -> String {
        if case ClipboardStoreError.inUse = error { return "Another copy of Quickbar is using it." }
        if error is KeychainKeyProvider.Failure { return "macOS did not give Quickbar its key from the Keychain." }
        return "It could not be opened."
    }

    /// Of the selected item, in `items`.
    private var selectedIndex: Int? {
        guard let selectedRow, rows.indices.contains(selectedRow), case .item(let index) = rows[selectedRow] else {
            return nil
        }
        return index
    }

    /// The row of the selected item, or of the one that took its place.
    private func rowToKeep(_ oldIndex: Int?) -> Int? {
        switch selection {
        case nil: nil
        case .access: rows.firstIndex { if case .access = $0 { true } else { false } }
        case .item(let id):
            (items.firstIndex { $0.id == id } ?? oldIndex.map { min($0, items.count - 1) }).flatMap(row(ofItem:))
        }
    }

    private func row(ofItem index: Int) -> Int? {
        rows.firstIndex { if case .item(index) = $0 { true } else { false } }
    }

    /// The last copy, pinned or not. While searching, the best match.
    private var firstRow: Int? {
        var index = items.indices.first
        if query.isEmpty, let unpinned = items.firstIndex(where: { !$0.pinned }) ?? items.indices.last {
            // The rest is in the order of copying.
            index = items[...unpinned].indices.max {
                (items[$0].lastCopied, items[$0].id) < (items[$1].lastCopied, items[$1].id)
            }
        }
        return index.flatMap(row(ofItem:)) ?? rows.indices.first
    }

    private func isHeader(_ row: Int) -> Bool {
        switch rows[row] {
        case .pinned, .day: true
        case .access, .item: false
        }
    }

    private func selection(_ row: Int) -> Selection? {
        switch rows[row] {
        case .access: .access
        case .item(let index): .item(items[index].id)
        case .pinned, .day: nil
        }
    }

    /// Skips the titles, and stops at both ends.
    func move(_ delta: Int) {
        guard var row = selectedRow else { return }
        choose()
        let step = delta < 0 ? -1 : 1
        var left = abs(delta)
        var next = row + step
        while left > 0, rows.indices.contains(next) {
            if !isHeader(next) {
                row = next
                left -= 1
            }
            next += step
        }
        select(row)
    }

    func select(_ row: Int) {
        guard rows.indices.contains(row), !isHeader(row) else { return }
        choose()
        view.select(row, scroll: true)
        guard row != selectedRow else { return }
        selectedRow = row
        selection = selection(row)
        showSelected(fromTop: true)
    }

    func isSelected(_ row: Int) -> Bool { row == selectedRow }

    var selectedItem: ClipboardItem? { selectedIndex.map { items[$0] } }

    /// Titles of groups and items, for tests.
    var rowTitles: [String] { rows.indices.compactMap { row($0)?.title } }

    private func row(_ index: Int) -> ClipRow? {
        if isWarmingUp { return index == 0 ? .header("Quickbar") : .item(title: "Quickbar", icon: Self.symbol(.text)) }
        guard rows.indices.contains(index), let title = title(ofRow: index) else { return nil }
        switch rows[index] {
        case .access: return .item(title: title, icon: Self.accessIcon)
        case .pinned, .day: return .header(title)
        case .item(let index): return .item(title: title, icon: icon(items[index]))
        }
    }

    private func title(ofRow index: Int) -> String? {
        guard rows.indices.contains(index) else { return nil }
        return switch rows[index] {
        case .access: Self.allowTitle
        case .pinned: "Pinned"
        case .day(let date): dayTitle(date)
        case .item(let index): title(items[index])
        }
    }

    /// For the action panel and the footer.
    var current: ResultItem? {
        switch selection {
        case nil: return nil
        case .access:
            return ResultItem(
                id: "clip:access", title: Self.allowTitle, detail: nil, kind: "", icon: nil, mainAction: allowAction,
                otherActions: [])
        case .item(let id):
            guard let item = selectedItem else { return nil }
            let actions = clipActions(for: item)
            return ResultItem(
                id: "clip:\(id)", title: title(item), detail: nil, kind: Self.name(item.kind), icon: nil,
                mainAction: actions[0], otherActions: Array(actions.dropFirst()))
        }
    }

    func showFooter(_ message: String?) { view.show(message: message, action: current?.mainAction.title) }

    // MARK: Filter

    private static let filters: [(title: String, kind: ClipKind?, symbol: String)] = [
        ("All types", nil, "tray.full"), ("Text", .text, "text.alignleft"), ("Links", .link, "link"),
        ("Images", .image, "photo"), ("Files", .file, "doc"), ("Colors", .color, "paintpalette"),
    ]

    var filterIndex: Int { Self.filters.firstIndex { $0.kind == kind } ?? 0 }

    /// The kinds to choose from, as actions.
    var filterItem: ResultItem {
        let choices = Self.filters.map { title, kind, symbol in
            Action(id: title, title: title, symbol: symbol, shortcut: nil, confirm: nil, keepsOpen: true) { [weak self] in
                self?.kind = kind
                self?.reload(keepsSelection: false)
            }
        }
        return ResultItem(
            id: Self.filterID, title: "Type", detail: nil, kind: "", icon: nil, mainAction: choices[0],
            otherActions: Array(choices.dropFirst()))
    }

    private func showFilter() {
        let title = Self.filters[filterIndex].title + " ▾"
        if view.filter.title != title { view.filter.title = title }
    }

    // MARK: Titles and icons

    private static func name(_ kind: ClipKind) -> String {
        switch kind {
        case .text: "Text"
        case .link: "Link"
        case .image: "Image"
        case .file: "File"
        case .color: "Color"
        }
    }

    private func title(_ item: ClipboardItem) -> String {
        switch item.kind {
        case .text, .color:
            let title = Self.oneLine(item.text, 200)
            return title.isEmpty ? "Blank text" : title
        case .link:
            let scheme = ["https://", "http://"].first { item.text.hasPrefix($0) } ?? ""
            return Self.oneLine(String(item.text.dropFirst(scheme.count).prefix(200)), 200)
        case .image:
            return item.imageSize.map { "Image " + Self.dimensions($0) } ?? "Image"
        case .file:
            let paths = item.paths
            let name = paths.first.map { ($0 as NSString).lastPathComponent } ?? "File"
            return paths.count > 1 ? "\(name) and \(paths.count - 1) more" : name
        }
    }

    /// The start of the text, with every run of spaces and line breaks as one space.
    private static func oneLine(_ text: String, _ length: Int) -> String {
        text.drop(while: \.isWhitespace).prefix(length).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func dimensions(_ size: CGSize) -> String { "\(Int(size.width)) × \(Int(size.height))" }

    private static let allowTitle = "Allow clipboard access"
    private static let accessIcon = NSImage(systemSymbolName: "hand.raised", accessibilityDescription: nil)
    private static let symbols: [ClipKind: NSImage] = Dictionary(uniqueKeysWithValues: filters.compactMap { filter in
        guard let kind = filter.kind,
              let image = NSImage(systemSymbolName: filter.symbol, accessibilityDescription: nil) else { return nil }
        return (kind, image)
    })
    private static func symbol(_ kind: ClipKind) -> NSImage? { symbols[kind] }

    private func icon(_ item: ClipboardItem) -> NSImage? {
        switch item.kind {
        case .text, .link: Self.symbol(item.kind)
        case .color: swatch(item.text)
        case .image: item.imageFile.flatMap { picture(.thumbnail($0)) } ?? Self.symbol(.image)
        case .file: picture(Self.typePicture(item)) ?? Self.symbol(.file)
        }
    }

    private static func typePicture(_ item: ClipboardItem) -> Picture {
        .type(((item.paths.first ?? "") as NSString).pathExtension.lowercased())
    }

    /// Nil until it is loaded, which this starts.
    private func picture(_ picture: Picture) -> NSImage? {
        if let known = pictures[picture] { return known }
        guard isOpen, !wanted.contains(picture) else { return nil }
        wanted.append(picture)
        // More than fit in the list, so these are out of view.
        if wanted.count > 40 { wanted.removeFirst() }
        loadPictures()
        return nil
    }

    private func loadPictures() {
        guard loading == nil else { return }
        loading = Task { [weak self] in
            while let self, !Task.isCancelled, let next = wanted.last, let store {
                let image: CGImage? = switch next {
                case .thumbnail(let file): await ClipboardWork.image(file, of: store, pixels: Self.thumbnailPixels)
                case .type(let type): await ClipboardWork.icon(ofType: type)
                }
                guard !Task.isCancelled else { return }
                // Its item was deleted meanwhile, or it is out of view.
                guard wanted.contains(next) else { continue }
                wanted.removeAll { $0 == next }
                if pictures.count > 500 { pictures = [:] }
                pictures[next] = .some(image.map { image in
                    if case .type = next { return NSImage(cgImage: image, size: NSSize(width: 128, height: 128)) }
                    return Self.image(image)
                })
                view.updateRows()
                if case .type = next, let item = selectedItem, item.kind == .file { showPreview(fromTop: false) }
            }
            if !Task.isCancelled { self?.loading = nil }
        }
    }

    /// How many images of the list are loaded, for tests.
    var thumbnailCount: Int {
        pictures.count { if case .thumbnail = $0.key { $0.value != nil } else { false } }
    }

    private static func image(_ image: CGImage) -> NSImage {
        NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    /// Nil if it is not a color that can be shown.
    private func swatch(_ hex: String) -> NSImage? {
        if let known = swatches[hex] { return known }
        guard let color = Self.color(hex) else { return Self.symbol(.color) }
        if swatches.count > 200 { swatches = [:] }
        let image = NSImage(size: NSSize(width: 160, height: 160), flipped: false) { rect in
            let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 8, dy: 8), xRadius: 28, yRadius: 28)
            color.setFill()
            shape.fill()
            // Keeps white visible on white.
            NSColor.separatorColor.setStroke()
            shape.lineWidth = 4
            shape.stroke()
            return true
        }
        swatches[hex] = image
        return image
    }

    /// Of "#rgb", "#rrggbb", and both with opacity at the end.
    static func color(_ hex: String) -> NSColor? {
        var digits = hex.trimmingCharacters(in: .whitespacesAndNewlines).drop { $0 == "#" }.compactMap(\.hexDigitValue)
        guard digits.count + 1 == hex.trimmingCharacters(in: .whitespacesAndNewlines).count else { return nil }
        if digits.count == 3 || digits.count == 4 { digits = digits.flatMap { [$0, $0] } }
        guard digits.count == 6 || digits.count == 8 else { return nil }
        let parts = stride(from: 0, to: digits.count, by: 2).map { CGFloat(digits[$0] * 16 + digits[$0 + 1]) / 255 }
        return NSColor(srgbRed: parts[0], green: parts[1], blue: parts[2], alpha: parts.count == 4 ? parts[3] : 1)
    }

    // MARK: Preview and details

    private func showSelected(fromTop: Bool) {
        showPreview(fromTop: fromTop)
        showDetails()
    }

    private func showDetails() { view.show(details: selectedItem.map(details) ?? []) }

    private func showPreview(fromTop: Bool) {
        let file = selectedItem?.imageFile
        if file != previewFile {
            previewLoading?.cancel()
            (previewFile, previewImage, previewFailed) = (file, nil, false)
            if let file { loadPreview(file) }
        }
        guard let item = selectedItem else {
            return view.show(selection == .access ? .text(accessText) : .nothing, fromTop: fromTop)
        }
        switch item.kind {
        case .text, .link: view.show(.text(previewText(item)), fromTop: fromTop)
        case .color: view.show(.picture(swatch(item.text), caption: item.text), fromTop: fromTop)
        case .image:
            view.show(
                .picture(previewImage, caption: previewFailed ? "The image could not be read." : ""), fromTop: fromTop)
        case .file:
            // Never the content, since macOS would ask before Quickbar may read some folders.
            if item.paths.count > 1 {
                view.show(.text(previewText(item)), fromTop: fromTop)
            } else {
                view.show(.picture(picture(Self.typePicture(item)), caption: item.text), fromTop: fromTop)
            }
        }
    }

    /// Counts scalars, because a single character can be of any length.
    private func previewText(_ item: ClipboardItem) -> String {
        String(item.text.unicodeScalars.prefix(Self.previewCharacters))
    }

    private func loadPreview(_ file: String) {
        guard let store else { return }
        previewLoading = Task { [weak self] in
            let image = await ClipboardWork.image(file, of: store, pixels: Self.previewPixels)
            guard let self, !Task.isCancelled, previewFile == file else { return }
            (previewImage, previewFailed) = (image.map(Self.image), image == nil)
            showPreview(fromTop: false)
        }
    }

    func details(for item: ClipboardItem) -> [(label: String, value: String)] {
        var rows = [("Source", source(item)), ("Type", Self.name(item.kind))]
        switch item.kind {
        case .text:
            let counted = count(item)
            rows.append(("Characters", counted.map { Self.number($0.characters) } ?? "..."))
            rows.append(("Words", counted.map { Self.number($0.words) } ?? "..."))
        case .link: rows.append(("Characters", Self.number(item.text.count)))
        case .file where item.paths.count > 1: rows.append(("Files", Self.number(item.paths.count)))
        case .image:
            rows.append(("Dimensions", item.imageSize.map(Self.dimensions) ?? "Unknown"))
            rows.append(("Size", item.byteCount.formatted(.byteCount(style: .file))))
        case .file, .color: break
        }
        rows.append(("Copied", item.copyCount == 1 ? "1 time" : "\(Self.number(item.copyCount)) times"))
        rows.append(("First copied", dateText(item.firstCopied)))
        rows.append(("Last copied", dateText(item.lastCopied)))
        if let text = item.imageText {
            let start = Self.oneLine(text, Self.imageTextCharacters)
            if !start.isEmpty { rows.append(("Text in image", start)) }
        }
        return rows.map { (label: $0.0, value: $0.1) }
    }

    /// The app's name once it is known, which takes the disk.
    private func source(_ item: ClipboardItem) -> String {
        guard let id = item.sourceBundleID else { return "Unknown" }
        if let name = appNames[id] { return name }
        if askedNames.insert(id).inserted {
            Task { [weak self, appName = system.appName] in
                let name = await ClipboardWork.run { appName(id) }
                guard let self, let name else { return }
                appNames[id] = name
                if isOpen { showDetails() }
            }
        }
        return id
    }

    /// Nil while it is being counted.
    private func count(_ item: ClipboardItem) -> (characters: Int, words: Int)? {
        if let known = counts[item.id] { return known }
        let text = item.text
        guard text.utf8.count > Self.countedAtOnce else {
            let counted = Self.count(text)
            counts[item.id] = counted
            return counted
        }
        if counting.insert(item.id).inserted {
            Task { [weak self] in
                let counted = await ClipboardWork.run { Self.count(text) }
                guard let self else { return }
                counting.remove(item.id)
                counts[item.id] = counted
                if isOpen { showDetails() }
            }
        }
        return nil
    }

    nonisolated static func count(_ text: String) -> (characters: Int, words: Int) {
        // Most text is ASCII, where every byte is a character, apart from "\r\n".
        guard text.utf8.allSatisfy({ $0 < 0x80 && $0 != 0x0D }) else {
            return (text.count, text.split(whereSeparator: \.isWhitespace).count)
        }
        var words = 0
        var inWord = false
        for byte in text.utf8 {
            let isSpace = byte == 0x20 || (0x09...0x0C).contains(byte)
            if !isSpace, !inWord { words += 1 }
            inWord = !isSpace
        }
        return (text.utf8.count, words)
    }

    private static func number(_ value: Int) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US")))
    }

    // MARK: Dates

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }

    private static let time = formatter("HH:mm")
    private static let day = formatter("MMMM d")
    private static let dayAndYear = formatter("MMMM d, yyyy")
    private static let dateAndTime = formatter("MMM d, yyyy 'at' HH:mm")

    /// "Today", "Yesterday", or nil.
    private func nearDay(_ date: Date) -> String? {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now())
        if calendar.isDate(date, inSameDayAs: today) { return "Today" }
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: today) else { return nil }
        return calendar.isDate(date, inSameDayAs: yesterday) ? "Yesterday" : nil
    }

    private func dayTitle(_ date: Date) -> String {
        if let near = nearDay(date) { return near }
        let isThisYear = Calendar.current.isDate(date, equalTo: now(), toGranularity: .year)
        return (isThisYear ? Self.day : Self.dayAndYear).string(from: date)
    }

    private func dateText(_ date: Date) -> String {
        nearDay(date).map { "\($0) at \(Self.time.string(from: date))" } ?? Self.dateAndTime.string(from: date)
    }

    // MARK: Actions

    /// The first one is what Enter does.
    func clipActions(for item: ClipboardItem) -> [Action] {
        func action(
            _ id: String, _ title: String, _ symbol: String, _ key: String? = nil,
            _ modifiers: NSEvent.ModifierFlags = [], confirm: String? = nil, keepsOpen: Bool = false,
            perform: @escaping @MainActor (ClipboardPage) -> Void
        ) -> Action {
            Action(
                id: id, title: title, symbol: symbol, shortcut: key.map { Shortcut(key: $0, modifiers: modifiers) },
                confirm: confirm, keepsOpen: keepsOpen
            ) { [weak self] in
                if let self { perform(self) }
            }
        }

        var actions = [
            action("paste", "Paste", "doc.on.clipboard", "\r") { page in
                page.withContent(of: item) { png in page.paste { item.write(to: $0, png: png) } }
            },
            action("copy", "Copy", "doc.on.doc", "\r", .command) { page in
                page.withContent(of: item) { png in
                    page.copy { item.write(to: $0, png: png) }
                }
            },
        ]
        if item.kind != .image {
            actions.append(action("plain", "Paste as Plain Text", "textformat", "\r", .shift) { page in
                page.paste { item.write(to: $0, plain: true) }
            })
        }
        actions.append(action(
            "pin", item.pinned ? "Unpin" : "Pin", item.pinned ? "pin.slash" : "pin", ".", .command, keepsOpen: true
        ) { $0.store?.setPinned(item.id, !item.pinned) })
        switch item.kind {
        case .link:
            actions.append(action("open", "Open", "arrow.up.forward.app") { $0.openLink(item.text) })
        case .file:
            actions.append(action("open", "Open", "arrow.up.forward.app") { page in
                page.withFiles(of: item) { urls in
                    page.system.open(urls, page.reporting("Could not open the file."))
                }
            })
            actions.append(action("reveal", "Show in Finder", "folder") { page in
                page.withFiles(of: item) { page.system.reveal($0) }
            })
        case .image:
            actions.append(action("save", "Save as File", "square.and.arrow.down", keepsOpen: true) { $0.save(item) })
        case .text, .color: break
        }
        actions.append(action("delete", "Delete", "trash", "x", .control, keepsOpen: true) {
            $0.store?.delete(item.id)
        })
        actions.append(action(
            "deleteAll", "Delete All", "trash.slash",
            confirm: "Delete all unpinned items? Older copies set aside are removed too.", keepsOpen: true
        ) { $0.deleteAll() })
        return actions
    }

    /// Pastes into the previous app, and says so if that did not work.
    func paste(_ write: (NSPasteboard) -> Void) {
        guard case .copiedOnly(let reason) = paster.paste(write, into: previousApp()), !paster.isAsking else { return }
        onMessage(reason)
    }

    func paste(text: String) { paste { Self.write(text, to: $0) } }

    func copy(text: String) { copy { Self.write(text, to: $0) } }

    private func copy(_ write: (NSPasteboard) -> Void) {
        if !paster.copy(write) { onMessage(Paster.failed) }
    }

    private static func write(_ text: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Reads the image first if it is one. The rest is in memory.
    private func withContent(of item: ClipboardItem, _ use: @escaping @MainActor (Data?) -> Void) {
        guard item.kind == .image else { return use(nil) }
        guard let file = item.imageFile, let store else { return onMessage(Paster.failed) }
        Task { [weak self] in
            guard let png = await ClipboardWork.png(file, of: store) else {
                self?.onMessage(Paster.failed)
                return
            }
            use(png)
        }
    }

    private func withFiles(of item: ClipboardItem, _ use: @escaping @MainActor ([URL]) -> Void) {
        let paths = item.paths
        Task { [weak self] in
            let urls = await ClipboardWork.existing(paths)
            if urls.isEmpty { self?.onMessage("Could not find the file.") } else { use(urls) }
        }
    }

    private func openLink(_ text: String) {
        let message = "Could not open the link."
        // Any other kind could make an app do something.
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()) else {
            return onMessage(message)
        }
        system.open([url], reporting(message))
    }

    private func reporting(_ message: String) -> ClipboardSystem.Done {
        { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in self?.onMessage(message) }
        }
    }

    private func save(_ item: ClipboardItem) {
        let failed = "Could not save the image."
        guard let file = item.imageFile, let store else { return onMessage(failed) }
        let (folder, date) = (system.downloads, now())
        Task { [weak self] in
            let name = await ClipboardWork.save(file, of: store, to: folder, at: date)
            self?.onMessage(name.map { "Saved to Downloads as \($0)." } ?? failed)
        }
    }

    private func deleteAll() {
        guard let store else { return }
        Task { [weak self] in
            let isDone = await ClipboardWork.run { store.deleteAllUnpinned() }
            self?.onChange()
            if !isDone { self?.onMessage("Could not delete everything. Try again.") }
        }
    }

    // MARK: Access

    private var accessText: String {
        let start = "macOS does not let Quickbar read the clipboard, so nothing new is kept.\n\n"
        return start + (shown == .on(.notAskedYet)
            ? "Press Enter, then allow it when macOS asks."
            : "Press Enter to open System Settings, then set Quickbar to Allow.")
    }

    private var allowAction: Action {
        Action(
            id: "allow", title: Self.allowTitle, symbol: "hand.raised", shortcut: Shortcut(key: "\r", modifiers: []),
            confirm: nil
        ) { [weak self] in
            guard let self else { return }
            guard case .on(_, .notAskedYet) = state() else { return system.openSettings() }
            Task { [weak self, ask = system.askForAccess] in
                if await !ClipboardWork.run(ask) { self?.onMessage("Copy something first, then allow it here.") }
            }
        }
    }
}
