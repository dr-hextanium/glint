import Foundation
import os
import Testing
@testable import QuickbarCore

private func feed(_ date: String, usd: String) -> Data {
    Data("""
        <Envelope><Cube><Cube time='\(date)'>
        <Cube currency='USD' rate='\(usd)'/><Cube currency='GBP' rate='0.84'/>
        <Cube currency='JPY' rate='162.9'/><Cube currency='CHF' rate='0.94'/>
        </Cube></Cube></Envelope>
        """.utf8)
}

/// What the store sees of the outside world, changeable by the test.
private final class World: Sendable {
    let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_768_400_000))
    let response = OSAllocatedUnfairLock<Result<Data, URLError>>(initialState: .success(feed("2026-01-13", usd: "1.03")))
    let fetches = OSAllocatedUnfairLock(initialState: 0)

    func store(_ directory: TemporaryDirectory) -> RateStore {
        RateStore(
            cache: directory.url.appendingPathComponent("folder/rates.json"),
            fetch: {
                self.fetches.withLock { $0 += 1 }
                return try self.response.withLock { $0 }.get()
            },
            now: { self.now.withLock { $0 } })
    }

    var count: Int { fetches.withLock { $0 } }
    func pass(_ hours: Double) { now.withLock { $0 += hours * 3600 } }
    func answer(_ result: Result<Data, URLError>) { response.withLock { $0 = result } }
}

private func usd(_ store: RateStore) -> ExactNumber? { store.snapshot?.rates["USD"] }

struct RateStoreTests {
    private let day = ISO8601DateFormatter().date(from: "2026-01-13T00:00:00Z")

    @Test func loadsOnceADay() async throws {
        let directory = try TemporaryDirectory(), world = World()
        let store = world.store(directory)
        #expect(store.asOf == nil)
        await store.refreshIfNeeded()
        await store.refreshIfNeeded()
        #expect(world.count == 1)
        #expect(store.asOf == day)
        #expect(usd(store) == ExactNumber(103, over: 100))
        world.pass(23)
        await store.refreshIfNeeded()
        #expect(world.count == 1)
        world.pass(2)
        world.answer(.success(feed("2026-01-14", usd: "1.05")))
        await store.refreshIfNeeded()
        #expect(world.count == 2)
        #expect(usd(store) == ExactNumber(105, over: 100))
    }

    @Test func keepsRatesAcrossRestarts() async throws {
        let directory = try TemporaryDirectory(), world = World()
        await world.store(directory).refreshIfNeeded()
        let restarted = world.store(directory)
        #expect(restarted.asOf == day)
        #expect(usd(restarted) == ExactNumber(103, over: 100))
        await restarted.refreshIfNeeded()
        #expect(world.count == 1)
    }

    /// Also when an older version left one that others can read.
    @Test func onlyTheOwnerCanReadTheFile() async throws {
        let directory = try TemporaryDirectory(), world = World()
        let file = directory.path("folder/rates.json")
        func mode() throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int
        }
        await world.store(directory).refreshIfNeeded()
        #expect(try mode() == 0o600)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file)
        let restarted = world.store(directory)
        #expect(try mode() == 0o600)
        world.pass(25)
        await restarted.refreshIfNeeded()
        #expect(try mode() == 0o600)
    }

    @Test(arguments: [
        "", "<html>sign in</html>", "<Envelope><Cube><Cube time='2026-01-20'></Cube></Cube></Envelope>",
        "<Envelope><Cube><Cube time='2026-01-20'><Cube currency='USD' rate='1.0'/>",
    ])
    func keepsGoodRatesAfterABadDownload(_ body: String) async throws {
        let directory = try TemporaryDirectory(), world = World()
        let store = world.store(directory)
        await store.refreshIfNeeded()
        world.pass(25)
        world.answer(.success(Data(body.utf8)))
        await store.refreshIfNeeded()
        #expect(world.count == 2)
        #expect(store.asOf == day)
        #expect(world.store(directory).asOf == day)
    }

    @Test(arguments: ["0", "-1", "abc", "nan"])
    func refusesImpossibleRates(_ rate: String) async throws {
        let directory = try TemporaryDirectory(), world = World()
        world.answer(.success(feed("2026-01-13", usd: rate)))
        let store = world.store(directory)
        await store.refreshIfNeeded()
        #expect(store.asOf == nil)
    }

    @Test func neverGoesBackToOlderRates() async throws {
        let directory = try TemporaryDirectory(), world = World()
        let store = world.store(directory)
        await store.refreshIfNeeded()
        world.pass(25)
        world.answer(.success(feed("2026-01-10", usd: "9")))
        await store.refreshIfNeeded()
        #expect(store.asOf == day)
        #expect(usd(store) == ExactNumber(103, over: 100))
    }

    @Test func ratesFromTheFutureDoNotBlockLaterOnes() async throws {
        let directory = try TemporaryDirectory(), world = World()
        world.answer(.success(feed("2027-06-01", usd: "9")))
        await world.store(directory).refreshIfNeeded()
        world.pass(25)
        world.answer(.success(feed("2026-01-14", usd: "1.05")))
        let store = world.store(directory)
        await store.refreshIfNeeded()
        #expect(usd(store) == ExactNumber(105, over: 100))
    }

    @Test func waitsBeforeRetryingAFailure() async throws {
        let directory = try TemporaryDirectory(), world = World()
        world.answer(.failure(URLError(.notConnectedToInternet)))
        let store = world.store(directory)
        await store.refreshIfNeeded()
        await store.refreshIfNeeded()
        #expect(world.count == 1)
        world.pass(1)
        world.answer(.success(feed("2026-01-13", usd: "1.03")))
        await store.refreshIfNeeded()
        #expect(world.count == 2)
        #expect(store.asOf == day)
    }

    @Test func ignoresADamagedCache() async throws {
        let directory = try TemporaryDirectory(), world = World()
        await world.store(directory).refreshIfNeeded()
        try Data("{oops".utf8).write(to: directory.url.appendingPathComponent("folder/rates.json"))
        let store = world.store(directory)
        #expect(store.asOf == nil)
        await store.refreshIfNeeded()
        #expect(store.asOf == day)
    }

    @Test func downloadsOnceForConcurrentCallers() async throws {
        let directory = try TemporaryDirectory(), world = World()
        let store = world.store(directory)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<20 { group.addTask { await store.refreshIfNeeded() } }
        }
        #expect(world.count == 1)
        #expect(store.asOf == day)
    }
}

/// Answers without a network, from the path: how many bytes, and whether it says so first. Sends until it is stopped.
private final class StubServer: URLProtocol, @unchecked Sendable {
    static let sent = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])
    private let isStopped = OSAllocatedUnfairLock(initialState: false)

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { isStopped.withLock { $0 = true } }

    override func startLoading() {
        guard let url = request.url, let count = Int(url.lastPathComponent) else { return }
        let headers = url.host() == "honest" ? ["Content-Length": "\(count)"] : [:]
        let code = url.host() == "broken" ? 500 : 200
        guard let response = HTTPURLResponse(
            url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Not on the thread that is told to stop.
        Thread.detachNewThread { [self] in
            var left = count
            while left > 0, !isStopped.withLock({ $0 }) {
                let size = min(left, 50_000)
                client?.urlProtocol(self, didLoad: Data(repeating: 32, count: size))
                left -= size
                Self.sent.withLock { $0[url.absoluteString, default: 0] += size }
                Thread.sleep(forTimeInterval: 0.002)
            }
            if left == 0 { client?.urlProtocolDidFinishLoading(self) }
        }
    }
}

struct RateDownloadTests {
    private func download(_ address: String) async throws -> Int {
        let session = StubServer.session()
        defer { session.invalidateAndCancel() }
        return try await RateStore.download(#require(URL(string: address)), in: session).count
    }

    @Test(arguments: [0, 2_000, 1_000_000])
    func aNormalAnswerArrives(_ count: Int) async throws {
        #expect(try await download("https://silent/\(count)") == count)
        #expect(try await download("https://honest/\(count)") == count)
    }

    @Test(arguments: ["https://silent/1000001", "https://honest/1000001"])
    func oneByteTooManyIsRefused(_ address: String) async {
        await #expect(throws: URLError(.dataLengthExceedsMaximum)) { try await download(address) }
    }

    @Test func aHugeAnswerIsStoppedOnTheWay() async {
        let address = "https://silent/2000000000"
        await #expect(throws: URLError(.dataLengthExceedsMaximum)) { try await download(address) }
        #expect(StubServer.sent.withLock { $0[address] ?? 0 } < 500_000_000)
    }

    @Test func anErrorPageIsRefused() async {
        await #expect(throws: URLError(.badServerResponse)) { try await download("https://broken/2000") }
    }
}
