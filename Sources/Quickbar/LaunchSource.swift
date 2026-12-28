import AppKit
import QuickbarCore

/// What `LaunchSource` needs to know to rank an item. Kept in memory by its source.
struct Candidate {
    let id: String
    let key: SearchKey
    /// Lower comes first when two items fit equally well.
    let rank: Int
}

@MainActor protocol CandidateSource: ResultSource {
    var candidates: [Candidate] { get }
    var usage: UsageStore { get }
}

extension CandidateSource {
    func results(for query: String) -> [ResultItem] { LaunchSource([self], usage: usage).results(for: query) }
}

/// Ranks apps, folders and commands in one list.
@MainActor final class LaunchSource: ResultSource {
    private let sources: [any CandidateSource]
    private let usage: UsageStore

    init(_ sources: [any CandidateSource], usage: UsageStore) {
        self.sources = sources
        self.usage = usage
    }

    func results(for query: String) -> [ResultItem] {
        ranked(sources.flatMap(\.candidates), query: query, key: \.key, id: \.id, usage: usage, rank: \.rank)
            .compactMap { item(id: $0.id) }
    }

    func item(id: String) -> ResultItem? { sources.lazy.compactMap { $0.item(id: id) }.first }
}
