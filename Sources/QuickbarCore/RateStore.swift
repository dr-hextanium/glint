import Foundation
import os

/// Euro reference rates of the European Central Bank. Keeps the last good ones with their date.
public final class RateStore: Sendable {
    /// Units of each currency for one euro, on one day.
    struct Snapshot: Sendable {
        let asOf: Date
        let rates: [String: ExactNumber]

        /// For sums in a single currency, which need no rates. The amounts in it mean nothing.
        static let sameCurrency = Snapshot(asOf: .distantPast, rates: Dictionary(
            uniqueKeysWithValues: "AUD BRL CAD CHF CNY CZK DKK GBP HKD HUF IDR ILS INR ISK JPY KRW MXN MYR NOK NZD PHP PLN RON SEK SGD THB TRY USD ZAR"
                .split(separator: " ").map { (String($0), ExactNumber.one) }))

        /// `USD`, `usd`, `dollars` or `$`.
        func unit(_ text: String) -> Unit? {
            let name = text.lowercased()
            let code = Self.names[name] ?? name.uppercased()
            guard code.count == 3 else { return nil }
            let rate = code == "EUR" ? ExactNumber.one : rates[code]
            guard let factor = ExactNumber.one.divided(by: rate) else { return nil }
            return Unit(symbol: code, factor: Number(factor), dimensions: Dimensions(text: "money"))
        }

        /// The date in the bank's own calendar, not shifted by the time zone here.
        func dateText(_ locale: Locale) -> String {
            var style = Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)
            style.timeZone = .gmt
            return asOf.formatted(style)
        }

        private static let names = [
            "$": "USD", "dollar": "USD", "dollars": "USD", "us dollar": "USD", "us dollars": "USD",
            "€": "EUR", "euro": "EUR", "euros": "EUR",
            "£": "GBP", "british pound": "GBP", "british pounds": "GBP", "pound sterling": "GBP",
            "pounds sterling": "GBP", "quid": "GBP", "¥": "JPY", "yen": "JPY", "japanese yen": "JPY",
            "swiss franc": "CHF", "swiss francs": "CHF", "canadian dollar": "CAD",
            "canadian dollars": "CAD", "australian dollar": "AUD", "australian dollars": "AUD",
            "indian rupee": "INR", "indian rupees": "INR", "chinese yuan": "CNY", "yuan": "CNY",
        ]
    }

    private struct State {
        var snapshot: Snapshot?
        var fetchedAt: Date?
        var failedAt: Date?
        var isFetching = false
    }

    /// What the cache file holds. Rates stay text, so nothing is rounded.
    private struct Saved: Codable {
        let asOf: Date
        let fetchedAt: Date
        let rates: [String: String]
    }

    private static let maximumAge: TimeInterval = 24 * 3600
    private static let retryDelay: TimeInterval = 15 * 60

    private let cache: URL
    private let fetch: @Sendable () async throws -> Data
    private let now: @Sendable () -> Date
    private let state: OSAllocatedUnfairLock<State>

    public init(
        cache: URL, fetch: @escaping @Sendable () async throws -> Data = RateStore.download,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.cache = cache
        self.fetch = fetch
        self.now = now
        // Older versions let others read it.
        Self.makePrivate(cache)
        var initial = State()
        if let data = try? Data(contentsOf: cache),
           let saved = try? JSONDecoder().decode(Saved.self, from: data),
           let snapshot = Self.snapshot(asOf: saved.asOf, saved.rates) {
            initial.snapshot = snapshot
            initial.fetchedAt = saved.fetchedAt
        }
        state = OSAllocatedUnfairLock(initialState: initial)
    }

    /// The day the current rates are from, nil without rates.
    public var asOf: Date? { snapshot?.asOf }

    var snapshot: Snapshot? { state.withLock { $0.snapshot } }

    /// Downloads new rates when the last ones are a day old. A bad download changes nothing.
    public func refreshIfNeeded() async {
        let time = now()
        let shouldFetch = state.withLock { state in
            // A clock that was wrong must not stop updates, so times in the future do not count.
            let isRecent = { (date: Date?, limit: TimeInterval) in
                date.map { (0..<limit).contains(time.timeIntervalSince($0)) } ?? false
            }
            guard !state.isFetching, !isRecent(state.fetchedAt, Self.maximumAge),
                  !isRecent(state.failedAt, Self.retryDelay) else { return false }
            state.isFetching = true
            return true
        }
        guard shouldFetch else { return }

        let feed = (try? await fetch()).flatMap(RateFeed.read)
        let new = feed.flatMap { Self.snapshot(asOf: $0.date, $0.rates) }
        let isAccepted = state.withLock { state in
            state.isFetching = false
            // Rates from a day that has not come yet are a mistake, and must not keep out later ones.
            let last = state.snapshot.map(\.asOf).flatMap { $0 > time ? nil : $0 } ?? .distantPast
            guard let new, new.asOf >= last else {
                state.failedAt = time
                return false
            }
            state.snapshot = new
            state.fetchedAt = time
            state.failedAt = nil
            return true
        }
        guard isAccepted, let feed else { return }
        let saved = Saved(asOf: feed.date, fetchedAt: time, rates: feed.rates)
        // Without the file the rates only have to be downloaded again after a restart.
        try? FileManager.default.createDirectory(
            at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(saved).write(to: cache, options: .atomic)
        Self.makePrivate(cache)
    }

    private static func makePrivate(_ file: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// Nil when a rate is impossible or the dollar is missing.
    private static func snapshot(asOf: Date, _ texts: [String: String]) -> Snapshot? {
        var rates: [String: ExactNumber] = [:]
        for (code, text) in texts {
            guard code.count == 3, let rate = ExactNumber(text: text), rate > .zero else { return nil }
            rates[code] = rate
        }
        return rates["USD"] == nil ? nil : Snapshot(asOf: asOf, rates: rates)
    }

    public static let download: @Sendable () async throws -> Data = {
        guard let url = URL(string: "https://www.ecb.europa.eu/stats/eurofxref/eurofxref-daily.xml")
        else { throw URLError(.badURL) }
        return try await download(url, in: .shared)
    }

    /// The bank's file has about 2 KB.
    static let sizeLimit = 1_000_000

    /// Stops as soon as the answer is too large, however it is packed and whatever size it claims.
    static func download(_ url: URL, in session: URLSession) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard response.expectedContentLength <= sizeLimit else { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < sizeLimit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }
}

private final class RateFeed: NSObject, XMLParserDelegate {
    private(set) var date: Date?
    private(set) var rates: [String: String] = [:]

    /// Nil unless the whole document is well formed.
    static func read(_ data: Data) -> (date: Date, rates: [String: String])? {
        let feed = RateFeed()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = feed
        guard parser.parse(), let date = feed.date else { return nil }
        return (date, feed.rates)
    }

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
        qualifiedName: String?, attributes: [String: String]
    ) {
        guard name == "Cube" else { return }
        if let time = attributes["time"] {
            // More than one day is a different file.
            if date != nil { parser.abortParsing() }
            date = try? Date(time, strategy: .iso8601.year().month().day())
        }
        if let code = attributes["currency"], let rate = attributes["rate"] { rates[code] = rate }
    }
}
