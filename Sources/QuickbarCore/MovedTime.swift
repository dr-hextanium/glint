import Foundation

/// Times in a place and some hours, in either order.
extension DateParser {
    /// `time in hawaii + 3 hours`, `5pm london - 30 minutes in tokyo`, `3 hours from now in hawaii`,
    /// `2 hours after 5pm london`, `time in tokyo at 5pm`.
    func movedTime(_ text: String) -> PlacedTime? {
        shifted(text) ?? counted(text) ?? arithmeticInPlace(text) ?? timeAtClock(text)
    }

    /// The last amount goes on top of what is before it, which can be moved already.
    private func shifted(_ text: String) -> PlacedTime? {
        let words = [("+", 1), ("-", -1), (" plus ", 1), (" minus ", -1), (" in ", 1)]
        let last = words.compactMap { word, sign in text.range(of: word, options: .backwards).map { ($0, sign) } }
            .filter { DateSpan(split(text[$0.0.upperBound...]).amount)?.hasTime == true }
            .max { $0.0.lowerBound < $1.0.lowerBound }
        guard let (range, sign) = last else { return nil }
        let head = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        let (amount, place) = split(text[range.upperBound...])
        guard var time = placedTime(head) ?? shifted(head), let span = DateSpan(amount) else { return nil }
        return move(&time, by: span, sign, amount) && (place.map { show(&time, in: $0) } ?? true) ? time : nil
    }

    /// `3 hours in tokyo`
    private func split(_ text: Substring) -> (amount: String, place: String?) {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard let range = text.range(of: " in ") else { return (text, nil) }
        return (String(text[..<range.lowerBound]), String(text[range.upperBound...]))
    }

    private func counted(_ text: String) -> PlacedTime? {
        for (word, sign) in [(" after ", 1), (" from ", 1), (" before ", -1)] {
            guard let range = text.range(of: word) else { continue }
            let amount = String(text[..<range.lowerBound])
            guard let span = DateSpan(amount), span.hasTime, var time = placedTime(String(text[range.upperBound...]))
            else { return nil }
            return move(&time, by: span, sign, amount) ? time : nil
        }
        return nil
    }

    /// `now + 3 hours in tokyo`: the first time is one here.
    private func arithmeticInPlace(_ text: String) -> PlacedTime? {
        guard let range = text.range(of: " in ", options: .backwards),
              let times = clockArithmetic(String(text[..<range.lowerBound])) else { return nil }
        var time = PlacedTime(
            moment: times.end, start: times.start, source: calendar.timeZone, target: calendar.timeZone,
            readAs: times.readAs, places: [])
        return show(&time, in: String(text[range.upperBound...])) ? time : nil
    }

    private func timeAtClock(_ text: String) -> PlacedTime? {
        guard let range = text.range(of: " at ", options: .backwards) else { return nil }
        for opening in ["what time is it in ", "what time will it be in ", "time in "] where text.hasPrefix(opening) {
            let place = text[..<range.lowerBound].dropFirst(opening.count)
            return placedTime("\(text[range.upperBound...]) in \(place)")
        }
        return nil
    }

    private func move(_ time: inout PlacedTime, by span: DateSpan, _ sign: Int, _ amount: String) -> Bool {
        var local = calendar
        local.timeZone = time.target
        guard let end = move(time.moment, by: span, sign, local), time.places.allSatisfy({ $0.isValid(at: end) })
        else { return false }
        time.moment = end
        time.readAs += " \(sign < 0 ? "-" : "+") \(amount)"
        return true
    }

    private func show(_ time: inout PlacedTime, in name: String) -> Bool {
        guard let place = Place.named(name, at: now, region: region), place.isValid(at: time.moment) else { return false }
        time.target = place.zone
        time.readAs += " in \(place.name)"
        time.places = time.places.dropLast(time.places.count > 1 ? 1 : time.places.count) + [place]
        return true
    }
}
