import Foundation

/// Answers questions about days, clock times and time zones, from a clock that tests can set.
struct DateParser {
    let now: Date
    let locale: Locale
    let calendar: Calendar

    init(now: Date, timeZone: TimeZone, locale: Locale) {
        self.now = now
        self.locale = locale
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = locale
        self.calendar = calendar
    }

    func answer(_ input: String) -> Answer? {
        let text = questionBody(input)
        guard text.count <= 100, !NumberText(locale: locale).isAmbiguous(input) else { return nil }
        guard text.contains(where: \.isLetter) else { return numericAnswer(text) ?? hoursBetween(text) }
        return timeDifference(text) ?? placedTime(text).map(clockAnswer) ?? clockArithmetic(text).map(clockAnswer)
            ?? movedTime(text).map(clockAnswer) ?? hoursBetween(text)
            ?? dayAnswer(text, isOneWord: !input.trimmingCharacters(in: .whitespaces).contains(where: \.isWhitespace))
    }

    // MARK: Time zones

    /// A moment, and the place whose clock shows it.
    struct PlacedTime {
        var moment: Date
        /// The day that `next day` counts from.
        let start: Date
        let source: TimeZone
        var target: TimeZone
        var readAs: String
        var places: [Place]
    }

    func placedTime(_ text: String) -> PlacedTime? { timeInPlace(text) ?? clockInPlace(text) }

    private func timeInPlace(_ text: String) -> PlacedTime? {
        var place: Substring?
        for opening in ["what time is it in ", "what time will it be in ", "current time in ", "time in ", "time now in ", "now in "]
        where text.hasPrefix(opening) {
            place = text.dropFirst(opening.count)
            break
        }
        if place == nil, text.hasSuffix(" time") { place = text.dropLast(" time".count) }
        guard let place, let found = Place.named(String(place), at: now, region: region), found.isValid(at: now)
        else { return nil }
        return PlacedTime(
            moment: now, start: now, source: calendar.timeZone, target: found.zone, readAs: "time in \(found.name)",
            places: [found])
    }

    /// `time difference between boston and london`
    private func timeDifference(_ text: String) -> Answer? {
        let opening = "time difference between "
        guard text.hasPrefix(opening) else { return nil }
        let names = text.dropFirst(opening.count).components(separatedBy: " and ")
        let places = names.compactMap { Place.named($0, at: now, region: region) }.filter { $0.isValid(at: now) }
        guard names.count == 2, places.count == 2 else { return nil }
        let seconds = places[1].zone.secondsFromGMT(for: now) - places[0].zone.secondsFromGMT(for: now)
        guard let hours = ExactNumber(Int128(abs(seconds)), over: 3600) else { return nil }
        let numbers = NumberText(locale: locale)
        let unit = hours == .one ? " hour" : " hours"
        let ahead = seconds == 0 ? "same time" : places[seconds > 0 ? 1 : 0].name + " is ahead"
        return Answer(
            display: numbers.display(hours) + unit, plain: numbers.plain(hours) + unit,
            readAs: "\(places[0].name) to \(places[1].name)",
            note: ([ahead] + places.compactMap(\.fullName)).joined(separator: ", "))
    }

    /// `5pm london in boston`, `5pm in london`, `5pm london`.
    private func clockInPlace(_ text: String) -> PlacedTime? {
        guard let (clock, rest) = Clock.prefix(of: text), !rest.isEmpty else { return nil }
        var from = rest
        var to: String?
        if rest.hasPrefix("in ") || rest.hasPrefix("to ") {
            from = ""
            to = String(rest.dropFirst(3))
            // `5pm in london in boston`
            for word in [" in ", " to "] {
                if let range = to?.range(of: word), let whole = to {
                    from = String(whole[..<range.lowerBound])
                    to = String(whole[range.upperBound...])
                }
            }
        } else {
            for word in [" in ", " to "] {
                if let range = rest.range(of: word) {
                    from = String(rest[..<range.lowerBound])
                    to = String(rest[range.upperBound...])
                    break
                }
            }
        }
        let source: Place
        if from.isEmpty {
            source = here
        } else {
            guard let place = Place.named(from, at: now, region: region) else { return nil }
            source = place
        }
        let target: Place
        if let to {
            guard let place = Place.named(to, at: now, region: region) else { return nil }
            target = place
        } else {
            target = here
        }
        var local = calendar
        local.timeZone = source.zone
        guard let moment = date(clock, on: now, local), source.isValid(at: moment),
              target.isValid(at: moment) else { return nil }
        return PlacedTime(
            moment: moment, start: moment, source: source.zone, target: target.zone,
            readAs: "\(timeText(moment, source.zone)) \(source.name) in \(target.name)", places: [source, target])
    }

    var region: String { locale.region?.identifier ?? "" }

    private var here: Place {
        let city = calendar.timeZone.identifier.split(separator: "/").last ?? "here"
        return Place(name: city.replacingOccurrences(of: "_", with: " ") + " time", zone: calendar.timeZone)
    }

    /// Nil for a time that the change to or from summer time skips or repeats.
    func date(_ clock: Clock, on day: Date, _ calendar: Calendar) -> Date? {
        var parts = calendar.dateComponents([.year, .month, .day], from: day)
        parts.hour = clock.hour
        parts.minute = clock.minute
        guard let date = calendar.date(from: parts) else { return nil }
        let matches = { (candidate: Date) in
            let found = calendar.dateComponents([.day, .hour, .minute], from: candidate)
            return found.day == parts.day && found.hour == clock.hour && found.minute == clock.minute
        }
        let others = [-3600, -1800, 1800, 3600].contains { matches(date + $0) }
        return matches(date) && !others ? date : nil
    }

    private func clockAnswer(_ placed: PlacedTime) -> Answer {
        let time = timeText(placed.moment, placed.target)
        var notes: [String] = []
        switch dayNumber(placed.moment, placed.target) - dayNumber(placed.start, placed.source) {
        case 0: break
        case 1: notes = ["next day"]
        case -1: notes = ["previous day"]
        default: notes = [dateText(placed.moment, in: placed.target)]
        }
        let places = placed.places
        for (index, place) in places.enumerated() {
            guard let name = place.fullName, !notes.contains("from " + name) else { continue }
            // The time is in the last place.
            notes.append(index < places.count - 1 ? "from " + name : places.count > 1 ? "in " + name : name)
        }
        return Answer(
            display: time, plain: time, readAs: placed.readAs,
            note: notes.isEmpty ? nil : notes.joined(separator: ", "))
    }

    private func dayNumber(_ date: Date, _ zone: TimeZone) -> Int {
        Int(((date.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: date))) / 86400).rounded(.down))
    }

    func timeText(_ date: Date, _ zone: TimeZone) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened).locale(locale)
        style.timeZone = zone
        // The narrow space before AM does not paste well.
        return date.formatted(style).replacingOccurrences(of: "\u{202F}", with: " ")
    }

    // MARK: Clock times

    /// `9am + 90 minutes`, `now + 2 hours`, `2 hours from now`, `20 minutes ago`, `in 1 day 3 hours`, `2 hours before 5pm`.
    func clockArithmetic(_ text: String) -> (start: Date, end: Date, readAs: String)? {
        var start: Date?
        var rest = ""
        var sign = 1
        var isNow = false
        if let (clock, tail) = Clock.prefix(of: text), let first = tail.first, "+-".contains(first) {
            start = date(clock, on: now, calendar)
            sign = first == "-" ? -1 : 1
            rest = tail.dropFirst().trimmingCharacters(in: .whitespaces)
        } else {
            for (ending, direction) in [(" from now", 1), (" ago", -1)] where text.hasSuffix(ending) {
                (isNow, sign) = (true, direction)
                rest = String(text.dropLast(ending.count))
            }
            for (opening, direction) in [("now + ", 1), ("now - ", -1), ("in ", 1)] where text.hasPrefix(opening) {
                (isNow, sign) = (true, direction)
                rest = String(text.dropFirst(opening.count))
            }
            if isNow {
                start = now
            } else {
                for (word, direction) in [(" from ", 1), (" after ", 1), (" before ", -1)] {
                    guard let range = text.range(of: word), let (clock, tail) = Clock.prefix(of: String(text[range.upperBound...])),
                          tail.isEmpty else { continue }
                    start = date(clock, on: now, calendar)
                    sign = direction
                    rest = String(text[..<range.lowerBound])
                }
            }
        }
        // `now + 2 days` is a day.
        guard let start, let span = DateSpan(rest), span.hasTime, isNow || !span.hasDays,
              let end = move(start, by: span, sign, calendar) else { return nil }
        return (start, end, "\(timeText(start, calendar.timeZone)) \(sign < 0 ? "-" : "+") \(rest)")
    }

    func move(_ start: Date, by span: DateSpan, _ sign: Int, _ calendar: Calendar) -> Date? {
        guard let day = calendar.date(byAdding: DateComponents(month: span.months * sign), to: start),
              let day = calendar.date(byAdding: DateComponents(day: span.days * sign), to: day) else { return nil }
        let end = day + Double(sign * span.minutes * 60)
        return (1900...9999).contains(calendar.component(.year, from: end)) ? end : nil
    }

    private func clockAnswer(_ times: (start: Date, end: Date, readAs: String)) -> Answer {
        clockAnswer(times.end, in: calendar.timeZone, onDayOf: times.start, readAs: times.readAs)
    }

    func clockAnswer(_ end: Date, in zone: TimeZone, onDayOf start: Date, readAs: String) -> Answer {
        let time = timeText(end, zone)
        let isSameDay = dayNumber(end, zone) == dayNumber(start, zone)
        return Answer(display: time, plain: time, readAs: readAs, note: isSameDay ? nil : dateText(end))
    }

    /// `hours between 9am and 5:30pm`, `9am to 5pm`, `5.30pm - 3pm`, `9:00 - 17:00`.
    private func hoursBetween(_ text: String) -> Answer? {
        var body = Substring(text)
        if body.hasPrefix("how many ") { body = body.dropFirst("how many ".count) }
        var isInMinutes = false
        for opening in ["hours ", "minutes ", "time ", "how long "] where body.hasPrefix(opening) {
            body = body.dropFirst(opening.count)
            isInMinutes = opening == "minutes "
            guard body.hasPrefix("between ") || body.hasPrefix("from ") else { return nil }
        }
        var separators = [" to ", " until ", " till ", "-"]
        for (opening, words) in [("between ", [" and "]), ("from ", [" to ", " until ", " till "])]
        where body.hasPrefix(opening) {
            body = body.dropFirst(opening.count)
            separators = words
        }
        guard body.utf8.first.map({ (48...57).contains($0) || $0 == UInt8(ascii: "n") || $0 == UInt8(ascii: "m") }) == true,
              let separator = separators.first(where: body.contains) else { return nil }
        let ends = body.components(separatedBy: separator).map { $0.trimmingCharacters(in: .whitespaces) }
        guard ends.count == 2, let (end, rest) = Clock.prefix(of: ends[1], allowsPoint: true), rest.isEmpty,
              let (start, tail) = Clock.prefix(of: ends[0], allowsPoint: true)
                ?? (end.isWritten24 ? Clock.morning(ends[0]) : nil), tail.isEmpty else { return nil }
        var minutes = end.hour * 60 + end.minute - start.hour * 60 - start.minute
        guard minutes != 0 else { return nil }
        var isNextDay = minutes < 0
        // Midnight as the end is the coming one.
        if isNextDay, separator == "-", end.hour * 60 + end.minute > 0 {
            // `5pm - 3pm` is 2 hours. `6pm - 7am` could be 11, or 13 until the morning.
            guard start.hour / 12 == end.hour / 12 || minutes == -12 * 60 else { return nil }
            (minutes, isNextDay) = (-minutes, false)
        }
        if isNextDay { minutes += 24 * 60 }
        guard let count = isInMinutes ? ExactNumber(Int128(minutes)) : ExactNumber(Int128(minutes), over: 60)
        else { return nil }
        let numbers = NumberText(locale: locale)
        let unit = (isInMinutes ? " minute" : " hour") + (count == .one ? "" : "s")
        return Answer(
            display: numbers.display(count) + unit, plain: numbers.plain(count) + unit,
            readAs: "\(start.text) to \(end.text)", note: isNextDay ? "next day" : nil)
    }

    // MARK: Days

    func dateText(_ date: Date, in zone: TimeZone? = nil) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)
        style.calendar = calendar
        style.timeZone = zone ?? calendar.timeZone
        return date.formatted(style)
    }
}

struct Clock {
    let hour: Int
    let minute: Int
    let text: String

    /// `5pm`, `3:30 pm`, `17:00`, `noon`. `5:30` alone could be morning or evening.
    /// `5.30pm` only where nothing else could be meant.
    static func prefix(of text: String, allowsPoint: Bool = false) -> (Clock, String)? {
        for (word, hour) in [("noon", 12), ("midnight", 0)] where text == word || text.hasPrefix(word + " ") {
            return (Clock(hour: hour, minute: 0, text: word), rest(text, word.count))
        }
        if let match = text.prefixMatch(of: /([0-9]{1,2})(?:([:.])([0-9]{2}))? ?(am|pm|a\.m\.|p\.m\.)(?![a-z])/),
           let hour = Int(match.1), let minute = Int(match.3 ?? "0"), (1...12).contains(hour), minute < 60,
           allowsPoint || match.2 != "." {
            let isEvening = match.4.hasPrefix("p")
            let clock = Clock(
                hour: hour % 12 + (isEvening ? 12 : 0), minute: minute,
                text: "\(hour)\(match.3.map { ":" + $0 } ?? "") \(isEvening ? "PM" : "AM")")
            return (clock, rest(text, match.0.count))
        }
        if let match = text.prefixMatch(of: /([0-9]{2}):([0-9]{2})(?![0-9:])/), let hour = Int(match.1),
           let minute = Int(match.2), hour < 24, minute < 60, hour > 12 || hour < 10 {
            return (Clock(hour: hour, minute: minute, text: String(match.0)), rest(text, match.0.count))
        }
        return nil
    }

    /// `17:00`, which has only one meaning.
    var isWritten24: Bool { hour > 12 && text.first?.isNumber == true && !text.hasSuffix("M") }

    /// `9:00` and `10:30`, next to a time such as `17:00`.
    static func morning(_ text: String) -> (Clock, String)? {
        guard let match = text.wholeMatch(of: /([0-9]{1,2}):([0-9]{2})/), let hour = Int(match.1), hour < 12,
              let minute = Int(match.2), minute < 60 else { return nil }
        return (Clock(hour: hour, minute: minute, text: text), "")
    }

    private static func rest(_ text: String, _ count: Int) -> String {
        text.dropFirst(count).trimmingCharacters(in: .whitespaces)
    }
}
