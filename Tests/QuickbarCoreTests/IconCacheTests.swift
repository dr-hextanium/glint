import AppKit
import QuickbarCore
import Testing
import UniformTypeIdentifiers

@MainActor @Suite struct IconCacheTests {
    private let directory: TemporaryDirectory
    private let cache = IconCache()

    init() throws { directory = try TemporaryDirectory() }

    /// A fake app whose icon is one plain color.
    private func makeColoredApp(_ path: String, _ color: CGColor) throws -> URL {
        let app = try makeApp(path, in: directory, bundleID: "test.\(UUID().uuidString)", info: ["CFBundleIconFile": "Icon"])
        try writeIcon(color, to: app)
        return app
    }

    private func writeIcon(_ color: CGColor, to app: URL) throws {
        let context = try #require(CGContext(
            data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        let file = app.appendingPathComponent("Contents/Resources/Icon.icns")
        let destination = try #require(
            CGImageDestinationCreateWithURL(file as CFURL, UTType.icns.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
    }

    private func center(_ image: NSImage?) throws -> NSColor {
        let image = try #require(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let color = NSBitmapImageRep(cgImage: image).colorAt(x: image.width / 2, y: image.height / 2)
        return try #require(color?.usingColorSpace(.sRGB))
    }

    private let red = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
    private let blue = CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)

    @Test func returnsOnlyWhatWasPreloaded() async throws {
        let app = try makeColoredApp("A.app", red)
        #expect(cache.icon(for: app) == nil)
        await cache.preload([app])
        let icon = try #require(cache.icon(for: app))
        #expect(icon.size == NSSize(width: 32, height: 32))
        #expect(icon.representations.map(\.pixelsWide) == [64])
        #expect(try center(icon).redComponent > 0.8)
        // The same place, written without the trailing slash.
        #expect(cache.icon(for: URL(fileURLWithPath: app.path, isDirectory: false)) === icon)
    }

    @Test func keepsTheIconOfAnUnchangedApp() async throws {
        let app = try makeColoredApp("A.app", red)
        await cache.preload([app])
        let icon = try #require(cache.icon(for: app))
        await cache.preload([app, app])
        #expect(cache.icon(for: app) === icon)
    }

    @Test func replacedAppGetsAFreshIcon() async throws {
        let app = try makeColoredApp("A.app", red)
        await cache.preload([app])
        let update = try makeColoredApp("staged/A.app", blue)
        try FileManager.default.removeItem(at: app)
        try FileManager.default.moveItem(at: update, to: app)
        await cache.preload([app])
        #expect(try center(cache.icon(for: app)).blueComponent > 0.8)
    }

    @Test func iconThatArrivesLateReplacesTheGenericOne() async throws {
        let app = try makeApp("A.app", in: directory, info: ["CFBundleIconFile": "Icon"])
        await cache.preload([app])
        #expect(cache.icon(for: app) != nil)
        try writeIcon(blue, to: app)
        await cache.preload([app])
        #expect(try center(cache.icon(for: app)).blueComponent > 0.8)
    }

    @Test func removedAppLosesItsIcon() async throws {
        let app = try makeColoredApp("A.app", red)
        await cache.preload([app])
        try FileManager.default.removeItem(at: app)
        await cache.preload([app])
        #expect(cache.icon(for: app) == nil)
        await cache.preload([])
    }

    /// Coming back to the main thread for every app would slow down a bar opened meanwhile.
    @Test func iconsArriveTogether() async throws {
        let apps = try (0..<3).map { try makeColoredApp("\($0).app", red) }
        var done = false
        let loading = Task {
            await cache.preload(apps)
            done = true
        }
        var counts: Set<Int> = []
        while !done {
            counts.insert(apps.count { cache.icon(for: $0) != nil })
            try await Task.sleep(for: .milliseconds(1))
        }
        await loading.value
        #expect(counts.isSubset(of: [0, 3]))
        #expect(apps.allSatisfy { cache.icon(for: $0) != nil })
    }

    /// The app cancels a load when the list changes or the bar closes again.
    @Test func cancelledLoadDoesNotBringBackADroppedIcon() async throws {
        let (a, b) = (try makeColoredApp("A.app", red), try makeColoredApp("B.app", blue))
        let first = Task { _ = await cache.preload([a, b]) }
        await Task.yield()
        first.cancel()
        await cache.preload([b])
        await first.value
        #expect(cache.icon(for: a) == nil)
        #expect(cache.icon(for: b) != nil)
        await cache.preload([a, b])
        #expect(cache.icon(for: a) != nil)
    }

    @Test func appNoLongerInTheListLosesItsIcon() async throws {
        let (a, b) = (try makeColoredApp("A.app", red), try makeColoredApp("B.app", blue))
        await cache.preload([a, b])
        await cache.preload([b])
        #expect(cache.icon(for: a) == nil)
        #expect(cache.icon(for: b) != nil)
    }
}
