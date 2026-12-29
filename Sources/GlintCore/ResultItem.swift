import AppKit

public struct Shortcut: Equatable {
    public let key: String
    public let modifiers: NSEvent.ModifierFlags

    public init(key: String, modifiers: NSEvent.ModifierFlags) {
        self.key = key
        self.modifiers = modifiers
    }
}

/// What an action found out before it can run.
public enum Finding: Sendable {
    /// A question to ask first, and what the answer runs instead of the action's own `perform`.
    case ask(String, then: @MainActor @Sendable () -> Void)
    /// There is nothing to do. A message to show instead.
    case say(String)
    /// It was reported already.
    case failed
}

/// Something that can be done with a result.
public struct Action {
    public let id: String
    public let title: String
    /// SF Symbol name.
    public let symbol: String
    public let shortcut: Shortcut?
    /// The question to ask before performing it, if any.
    public let confirm: String?
    /// Finds the question first, when that takes a while. The action then runs only once it is answered.
    public let find: (@MainActor () async -> Finding)?
    /// The bar stays open and lists its results again afterwards.
    public let keepsOpen: Bool
    public let perform: @MainActor () -> Void

    public init(
        id: String, title: String, symbol: String, shortcut: Shortcut?, confirm: String?,
        find: (@MainActor () async -> Finding)? = nil, keepsOpen: Bool = false,
        perform: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.shortcut = shortcut
        self.confirm = confirm
        self.find = find
        self.keepsOpen = keepsOpen
        self.perform = perform
    }

    /// The same action with its question known.
    public func asking(_ question: String, then perform: @escaping @MainActor () -> Void) -> Action {
        Action(
            id: id, title: title, symbol: symbol, shortcut: shortcut, confirm: question, keepsOpen: keepsOpen,
            perform: perform)
    }
}

/// One row in the bar.
public struct ResultItem {
    /// Also the ID under which its use is counted.
    public let id: String
    public let title: String
    public let detail: String?
    public let kind: String
    /// Nil while it is not loaded.
    public let icon: NSImage?
    /// Only for a calculation, which has a row of its own look and is never counted as used.
    public let answer: Answer?
    /// What Enter does. Read on every keystroke, for the footer.
    public let mainAction: Action
    private let makeOthers: @MainActor () -> [Action]

    /// Everything that can be done, starting with the main action. Made on each call, so it fits the moment.
    /// That can take a look at the disk and the running apps, so not while typing.
    @MainActor public var actions: [Action] { [mainAction] + makeOthers() }

    public init(
        id: String, title: String, detail: String?, kind: String, icon: NSImage?, answer: Answer? = nil,
        mainAction: Action, otherActions: @autoclosure @escaping @MainActor () -> [Action]
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.kind = kind
        self.icon = icon
        self.answer = answer
        self.mainAction = mainAction
        makeOthers = otherActions
    }
}

@MainActor public protocol ResultSource {
    /// Best first. Runs on every keystroke, so it reads only memory.
    func results(for query: String) -> [ResultItem]
    /// The item with this ID, or nil. Finds the favorites, also while typing, so it reads only memory.
    func item(id: String) -> ResultItem?
}

public extension ResultSource {
    /// For sources without favorites.
    func item(id: String) -> ResultItem? { nil }
}
