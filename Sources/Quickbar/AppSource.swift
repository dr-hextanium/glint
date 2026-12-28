import CoreServices
import Foundation
import QuickbarCore

/// Installed apps as results.
@MainActor final class AppSource: CandidateSource {
    var apps: [AppEntry] = [] {
        didSet {
            byID = Dictionary(apps.map { ($0.url.path, $0) }, uniquingKeysWith: { first, _ in first })
            let helpers = AppEntry.helpers(in: apps)
            candidates = apps.map {
                Candidate(id: $0.url.path, key: $0.key, rank: helpers.contains($0.url) ? 3 : 0)
            }
        }
    }
    private(set) var candidates: [Candidate] = []
    private var byID: [String: AppEntry] = [:]
    private let icons: IconCache
    let usage: UsageStore
    private let actions: FinderActions

    init(icons: IconCache, usage: UsageStore, actions: FinderActions) {
        self.icons = icons
        self.usage = usage
        self.actions = actions
    }

    func item(id: String) -> ResultItem? { byID[id].map(item) }

    private func item(_ app: AppEntry) -> ResultItem {
        ResultItem(
            id: app.url.path, title: app.name, detail: nil, kind: "Application", icon: icons.icon(for: app.url),
            mainAction: actions.mainAction(for: app),
            otherActions: self.actions.otherActions(for: app, usage: self.usage))
    }

    /// When macOS last saw each app in use, by path. Asks Spotlight, so not for the main thread.
    nonisolated static func lastUsedDates(_ paths: [String]) -> [String: Date] {
        var dates: [String: Date] = [:]
        for path in paths {
            guard let item = MDItemCreate(nil, path as CFString) else { continue }
            dates[path] = MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
        }
        return dates
    }
}
