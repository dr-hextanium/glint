import Foundation

/// The cities and countries that come with Quickbar. Written by Scripts/make-places.py.
///
/// The file stays mapped and is searched in place, so it takes no time to read and little memory.
struct PlaceIndex: Sendable {
    /// Where the data is from, and its license.
    let source: String
    let zones: [String]
    /// Countries, US states and Canadian provinces.
    let details: [String]
    /// `Name|number of its time zone` lines, sorted by `Place.key`. With `|number of its detail` when a
    /// place in another time zone has that name too, and for cities in the US and Canada.
    private let lines: Data

    static var file: URL? { Bundle.module.url(forResource: "places", withExtension: "txt") }

    static func load() -> PlaceIndex? {
        guard let url = file, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return PlaceIndex(data)
    }

    init?(_ data: Data) {
        let parts = data.split(separator: UInt8(ascii: "\n"), maxSplits: 3)
        guard parts.count == 4 else { return nil }
        source = String(decoding: parts[0], as: UTF8.self)
        zones = String(decoding: parts[1], as: UTF8.self).components(separatedBy: ",")
        details = String(decoding: parts[2], as: UTF8.self).components(separatedBy: "|")
        lines = parts[3]
    }

    var names: [String] {
        lines.split(separator: UInt8(ascii: "\n")).compactMap { entry($0)?.name }
    }

    /// `key` is a name as `Place.key` returns it.
    func place(_ key: String) -> (name: String, zone: String, detail: String?)? {
        let key = Array(key.utf8)
        var low = lines.startIndex, high = lines.endIndex
        while low < high {
            let middle = low + (high - low) / 2
            let start = lines[low..<middle].lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? low
            let end = lines[middle..<high].firstIndex(of: UInt8(ascii: "\n")) ?? high
            guard let found = entry(lines[start..<end]) else { return nil }
            let foundKey = Array(Place.key(found.name).utf8)
            if foundKey == key {
                guard zones.indices.contains(found.zone),
                      found.detail.map(details.indices.contains) ?? true else { return nil }
                return (found.name, zones[found.zone], found.detail.map { details[$0] })
            }
            if foundKey.lexicographicallyPrecedes(key) { low = min(end + 1, high) } else { high = start }
        }
        return nil
    }

    private func entry(_ line: Data) -> (name: String, zone: Int, detail: Int?)? {
        let parts = line.split(separator: UInt8(ascii: "|")).map { String(decoding: $0, as: UTF8.self) }
        guard (2...3).contains(parts.count), let zone = Int(parts[1]) else { return nil }
        return (parts[0], zone, parts.count == 3 ? Int(parts[2]) : nil)
    }
}
