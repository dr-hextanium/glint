import Foundation

/// Answers questions about days, clock times and time zones, from a clock that tests can set.
struct DateParser {
    let now: Date
    let locale: Locale
    private let calendar: Calendar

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
        guard text.count <= 100, text.contains(where: \.isLetter), !NumberText(locale: locale).isAmbiguous(input)
        else { return nil }
        return timeDifference(text) ?? timeInPlace(text) ?? clockInPlace(text) ?? clockArithmetic(text) ?? hoursBetween(text)
            ?? daysUntil(text) ?? daysBetween(text) ?? shiftedDate(text) ?? weekday(text)
    }

    // MARK: Time zones

    private func timeInPlace(_ text: String) -> Answer? {
        var place: Substring?
        for opening in ["what time is it in ", "current time in ", "time in ", "time now in ", "now in "]
        where text.hasPrefix(opening) {
            place = text.dropFirst(opening.count)
            break
        }
        if place == nil, text.hasSuffix(" time") { place = text.dropLast(" time".count) }
        guard let place, let found = Place.named(String(place), at: now, region: region), found.isValid(at: now)
        else { return nil }
        return clockAnswer(now, in: found.zone, from: calendar.timeZone, readAs: "time in \(found.name)", places: [found])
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
    private func clockInPlace(_ text: String) -> Answer? {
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
        return clockAnswer(
            moment, in: target.zone, from: source.zone,
            readAs: "\(timeText(moment, source.zone)) \(source.name) in \(target.name)", places: [source, target])
    }

    private var region: String { locale.region?.identifier ?? "" }

    private var here: Place {
        let city = calendar.timeZone.identifier.split(separator: "/").last ?? "here"
        return Place(name: city.replacingOccurrences(of: "_", with: " ") + " time", zone: calendar.timeZone)
    }

    /// Nil for a time that the change to or from summer time skips or repeats.
    private func date(_ clock: Clock, on day: Date, _ calendar: Calendar) -> Date? {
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

    private func clockAnswer(
        _ moment: Date, in zone: TimeZone, from source: TimeZone, readAs: String, places: [Place]
    ) -> Answer {
        let time = timeText(moment, zone)
        var notes: [String] = []
        switch dayNumber(moment, zone) - dayNumber(moment, source) {
        case 1...: notes = ["next day"]
        case ..<0: notes = ["previous day"]
        default: break
        }
        for (index, place) in places.enumerated() {
            guard let name = place.fullName, !notes.contains("from " + name) else { continue }
            // The time is in the last place.
            notes.append(index < places.count - 1 ? "from " + name : places.count > 1 ? "in " + name : name)
        }
        return Answer(
            display: time, plain: time, readAs: readAs,
            note: notes.isEmpty ? nil : notes.joined(separator: ", "))
    }

    private func dayNumber(_ date: Date, _ zone: TimeZone) -> Int {
        Int(((date.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: date))) / 86400).rounded(.down))
    }

    private func timeText(_ date: Date, _ zone: TimeZone) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened).locale(locale)
        style.timeZone = zone
        // The narrow space before AM does not paste well.
        return date.formatted(style).replacingOccurrences(of: "\u{202F}", with: " ")
    }

    // MARK: Clock times

    /// `9am + 90 minutes`, `now + 2 hours`, `2 hours from now`, `20 minutes ago`.
    private func clockArithmetic(_ text: String) -> Answer? {
        var start: Date?
        var rest = ""
        var sign = 1
        if let (clock, tail) = Clock.prefix(of: text), let first = tail.first, "+-".contains(first) {
            start = date(clock, on: now, calendar)
            sign = first == "-" ? -1 : 1
            rest = tail.dropFirst().trimmingCharacters(in: .whitespaces)
        } else {
            for (ending, direction) in [(" from now", 1), (" ago", -1)] where text.hasSuffix(ending) {
                start = now
                sign = direction
                rest = String(text.dropLast(ending.count))
            }
            for (opening, direction) in [("now + ", 1), ("now - ", -1)] where text.hasPrefix(opening) {
                start = now
                sign = direction
                rest = String(text.dropFirst(opening.count))
            }
        }
        guard let start, let minutes = Self.minutes(rest) else { return nil }
        let end = start + Double(sign * minutes * 60)
        return clockAnswer(
            end, in: calendar.timeZone, onDayOf: start,
            readAs: "\(timeText(start, calendar.timeZone)) \(sign < 0 ? "-" : "+") \(rest)")
    }

    private func clockAnswer(_ end: Date, in zone: TimeZone, onDayOf start: Date, readAs: String) -> Answer {
        let time = timeText(end, zone)
        let isSameDay = dayNumber(end, zone) == dayNumber(start, zone)
        return Answer(display: time, plain: time, readAs: readAs, note: isSameDay ? nil : dateText(end))
    }

    /// `90 minutes`, `2 hours`, `1.5 hours`, `1 hour 30 minutes`.
    private static func minutes(_ text: String) -> Int? {
        let words = text.split(separator: " ").filter { $0 != "and" }
        guard !words.isEmpty, words.count.isMultiple(of: 2), words.count <= 4 else { return nil }
        var total = ExactNumber.zero
        var smallest = 61
        for index in stride(from: 0, to: words.count, by: 2) {
            let size = ["hour": 60, "hours": 60, "hr": 60, "hrs": 60, "h": 60,
                        "minute": 1, "minutes": 1, "min": 1, "mins": 1][String(words[index + 1])]
            guard let size, size < smallest, let count = ExactNumber(text: words[index]), count >= .zero,
                  let part = count.times(ExactNumber(Int128(size))), let sum = total.plus(part)
            else { return nil }
            total = sum
            smallest = size
        }
        guard total.isInteger, total.numerator <= 60 * 24 * 366 else { return nil }
        return Int(total.numerator)
    }

    /// `hours between 9am and 5:30pm`, `9am to 5pm`.
    private func hoursBetween(_ text: String) -> Answer? {
        var body = text
        var separator = " to "
        for opening in ["hours between ", "time between ", "how many hours between "]
        where text.hasPrefix(opening) {
            body = String(text.dropFirst(opening.count))
            separator = " and "
        }
        let ends = body.components(separatedBy: separator)
        guard ends.count == 2, let (start, tail) = Clock.prefix(of: ends[0]), tail.isEmpty,
              let (end, rest) = Clock.prefix(of: ends[1]), rest.isEmpty else { return nil }
        var minutes = end.hour * 60 + end.minute - start.hour * 60 - start.minute
        guard minutes != 0 else { return nil }
        let isNextDay = minutes < 0
        if isNextDay { minutes += 24 * 60 }
        guard let hours = ExactNumber(Int128(minutes), over: 60) else { return nil }
        let numbers = NumberText(locale: locale)
        let unit = hours == .one ? " hour" : " hours"
        return Answer(
            display: numbers.display(hours) + unit, plain: numbers.plain(hours) + unit,
            readAs: "\(start.text) to \(end.text)", note: isNextDay ? "next day" : nil)
    }

    // MARK: Days

    private struct Day {
        let date: Date
        let hasYear: Bool
    }

    private var today: Date { calendar.startOfDay(for: now) }

    /// `days until march 3`, `weeks since jan 1`.
    private func daysUntil(_ text: String) -> Answer? {
        var body = Substring(text)
        if body.hasPrefix("how many ") { body = body.dropFirst("how many ".count) }
        guard let unit = ["days ", "weeks "].first(where: { body.hasPrefix($0) }) else { return nil }
        body = body.dropFirst(unit.count)
        for word in ["until ", "till ", "to ", "since "] where body.hasPrefix(word) {
            let isPast = word == "since "
            guard let day = day(String(body.dropFirst(word.count)), isPast: isPast) else { return nil }
            let count = days(from: today, to: day.date) * (isPast ? -1 : 1)
            // `days until` a day that is over
            guard count >= 0 else { return nil }
            return countAnswer(
                count, inWeeks: unit == "weeks ",
                readAs: "\(unit)\(isPast ? "since" : "until") \(dateText(day.date))")
        }
        return nil
    }

    private func daysBetween(_ text: String) -> Answer? {
        var body = Substring(text)
        if body.hasPrefix("how many ") { body = body.dropFirst("how many ".count) }
        for (opening, separator) in [(" between ", " and "), (" from ", " to ")] {
            for unit in ["days", "weeks"] where body.hasPrefix(unit + opening) {
                let ends = body.dropFirst(unit.count + opening.count).components(separatedBy: separator)
                guard ends.count == 2, var start = day(ends[0], inYearOf: now) else { return nil }
                if !start.hasYear, let last = day(ends[1], inYearOf: now), last.hasYear {
                    // `dec 20 and jan 5 2026`: the year counts for both.
                    guard let first = day(ends[0], isPast: true, from: last.date) else { return nil }
                    start = first
                }
                guard var end = day(ends[1], inYearOf: start.date) else { return nil }
                if end.date < start.date, !end.hasYear {
                    // `dec 20 to jan 5`
                    guard let next = day(ends[1], isPast: false, from: start.date) else { return nil }
                    end = next
                }
                return countAnswer(
                    abs(days(from: start.date, to: end.date)), inWeeks: unit == "weeks",
                    readAs: "\(dateText(start.date)) to \(dateText(end.date))")
            }
        }
        return nil
    }

    private func countAnswer(_ days: Int, inWeeks: Bool, readAs: String) -> Answer {
        let numbers = NumberText(locale: locale)
        func text(_ count: Int, _ unit: String) -> String {
            numbers.display(ExactNumber(Int128(count))) + " " + unit + (count == 1 ? "" : "s")
        }
        guard inWeeks, days >= 7 else {
            return Answer(display: text(days, "day"), plain: "\(days)", readAs: readAs, note: nil)
        }
        let rest = days % 7
        let display = text(days / 7, "week") + (rest == 0 ? "" : " " + text(rest, "day"))
        return Answer(display: display, plain: display, readAs: readAs, note: nil)
    }

    /// `45 days from now`, `3 weeks before june 1`, `today + 100 days`, `30 days ago`.
    private func shiftedDate(_ text: String) -> Answer? {
        var amount = "", start = ""
        var sign = 1
        if text.hasSuffix(" ago") {
            (amount, start, sign) = (String(text.dropLast(4)), "today", -1)
        } else if text.hasPrefix("in "), text.dropFirst(3).first?.isNumber == true {
            (amount, start) = (String(text.dropFirst(3)), "today")
        } else {
            for (word, direction) in [(" from ", 1), (" after ", 1), (" before ", -1)] {
                guard let range = text.range(of: word) else { continue }
                amount = String(text[..<range.lowerBound])
                start = String(text[range.upperBound...])
                sign = direction
                if start == "now" { start = "today" }
                break
            }
            if amount.isEmpty {
                for (word, direction) in [(" + ", 1), (" - ", -1), (" plus ", 1), (" minus ", -1)] {
                    guard let range = text.range(of: word) else { continue }
                    start = String(text[..<range.lowerBound])
                    amount = String(text[range.upperBound...])
                    sign = direction
                    break
                }
            }
        }
        let parts = amount.split(separator: " ")
        guard parts.count == 2, let count = Int(parts[0]), (0...100_000).contains(count),
              parts[0].allSatisfy(\.isNumber), let day = day(start, isPast: false) else { return nil }
        let unit = parts[1].hasSuffix("s") ? String(parts[1].dropLast()) : String(parts[1])
        var step = DateComponents()
        switch unit {
        case "day": step.day = count * sign
        case "week": step.day = count * 7 * sign
        case "month": step.month = count * sign
        case "year": step.year = count * sign
        default: return nil
        }
        guard let end = calendar.date(byAdding: step, to: day.date), isShowable(end) else { return nil }
        let isMonthly = step.month != nil || step.year != nil
        let isShortened = isMonthly
            && calendar.component(.day, from: end) != calendar.component(.day, from: day.date)
        return dateAnswer(
            end, readAs: "\(dateText(day.date)) \(sign < 0 ? "-" : "+") \(amount)",
            note: isShortened ? "last day of the month" : nil)
    }

    private func weekday(_ text: String) -> Answer? {
        for opening in ["what day is ", "what day was ", "what weekday is ", "day of week "]
        where text.hasPrefix(opening) {
            guard let day = day(String(text.dropFirst(opening.count)), isPast: opening.contains("was"))
            else { return nil }
            return dateAnswer(day.date, readAs: "day of \(dateText(day.date))", note: nil)
        }
        return nil
    }

    private func dateAnswer(_ date: Date, readAs: String, note: String?) -> Answer {
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        style = style.weekday(.abbreviated).day().month(.abbreviated).year()
        return Answer(display: date.formatted(style), plain: dateText(date), readAs: readAs, note: note)
    }

    private func dateText(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return date.formatted(style)
    }

    /// Whole calendar days, also when one of them has 23 or 25 hours.
    private func days(from start: Date, to end: Date) -> Int {
        dayNumber(end, calendar.timeZone) - dayNumber(start, calendar.timeZone)
    }

    /// Before 1900 calendars differ too much between countries.
    private func isShowable(_ date: Date) -> Bool {
        calendar.component(.era, from: date) == 1
            && (1900...9999).contains(calendar.component(.year, from: date))
    }

    // MARK: Reading a day

    /// Without a year, the next such day, or the latest when `isPast`. Both can be `start` itself.
    private func day(_ text: String, isPast: Bool, from start: Date? = nil) -> Day? {
        guard let parts = dayParts(text) else { return nil }
        if let year = parts.year { return date(year, parts.month, parts.day).map { Day(date: $0, hasYear: true) } }
        let start = start ?? today
        let year = calendar.component(.year, from: start)
        // Up to 8 years, for February 29.
        for offset in 0...8 {
            guard let date = date(year + (isPast ? -offset : offset), parts.month, parts.day) else { continue }
            if isPast ? date <= start : date >= start { return Day(date: date, hasYear: false) }
        }
        return nil
    }

    private func day(_ text: String, inYearOf date: Date) -> Day? {
        guard let parts = dayParts(text) else { return nil }
        let year = parts.year ?? calendar.component(.year, from: date)
        return self.date(year, parts.month, parts.day).map { Day(date: $0, hasYear: parts.year != nil) }
    }

    /// Nil for days that do not exist, such as February 30.
    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date? {
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)),
              calendar.dateComponents([.month, .day], from: date) == DateComponents(month: month, day: day),
              isShowable(date) else { return nil }
        return calendar.startOfDay(for: date)
    }

    /// `march 3`, `3rd of march 2027`, `2027-03-03`, `today`, `christmas`. Not `3/4/2027`, which
    /// is April in most countries.
    private func dayParts(_ text: String) -> (year: Int?, month: Int, day: Int)? {
        if let offset = ["today": 0, "tomorrow": 1, "yesterday": -1][text] {
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            guard let year = parts.year, let month = parts.month, let day = parts.day else { return nil }
            return (year, month, day)
        }
        if let (month, day) = Self.holidays[text] { return (nil, month, day) }
        if let match = text.wholeMatch(of: /([0-9]{4})-([0-9]{2})-([0-9]{2})/),
           let year = Int(match.1), let month = Int(match.2), let day = Int(match.3) {
            return (year, month, day)
        }
        let monthFirst = text.wholeMatch(of: /([a-z]+)\.? ([0-9]{1,2})(?:st|nd|rd|th)?(?:,? ([0-9]{4}))?/)
        let dayFirst = text.wholeMatch(of: /([0-9]{1,2})(?:st|nd|rd|th)? (?:of )?([a-z]+)\.?(?:,? ([0-9]{4}))?/)
        guard let name = monthFirst?.1 ?? dayFirst?.2, let day = Int(monthFirst?.2 ?? dayFirst?.1 ?? ""),
              let month = Self.month(String(name)) else { return nil }
        return ((monthFirst?.3 ?? dayFirst?.3).flatMap { Int($0) }, month, day)
    }

    private static func month(_ name: String) -> Int? {
        let months = ["january", "february", "march", "april", "may", "june", "july", "august",
                      "september", "october", "november", "december"]
        return months.firstIndex { $0 == name || $0.prefix(3) == name || name == "sept" && $0 == "september" }
            .map { $0 + 1 }
    }

    private static let holidays = [
        "christmas": (12, 25), "christmas eve": (12, 24), "halloween": (10, 31), "new year": (1, 1),
        "new years": (1, 1), "new year's": (1, 1), "new year's eve": (12, 31),
        "valentine's day": (2, 14), "valentines day": (2, 14),
    ]
}

private struct Clock {
    let hour: Int
    let minute: Int
    let text: String

    /// `5pm`, `3:30 pm`, `17:00`, `noon`. `5:30` alone could be morning or evening.
    static func prefix(of text: String) -> (Clock, String)? {
        for (word, hour) in [("noon", 12), ("midnight", 0)] where text == word || text.hasPrefix(word + " ") {
            return (Clock(hour: hour, minute: 0, text: word), rest(text, word.count))
        }
        if let match = text.prefixMatch(of: /([0-9]{1,2})(?::([0-9]{2}))? ?(am|pm|a\.m\.|p\.m\.)(?![a-z])/),
           let hour = Int(match.1), let minute = Int(match.2 ?? "0"), (1...12).contains(hour), minute < 60 {
            let isEvening = match.3.hasPrefix("p")
            let clock = Clock(
                hour: hour % 12 + (isEvening ? 12 : 0), minute: minute,
                text: "\(hour)\(match.2.map { ":" + $0 } ?? "") \(isEvening ? "PM" : "AM")")
            return (clock, rest(text, match.0.count))
        }
        if let match = text.prefixMatch(of: /([0-9]{2}):([0-9]{2})(?![0-9:])/), let hour = Int(match.1),
           let minute = Int(match.2), hour < 24, minute < 60, hour > 12 || hour < 10 {
            return (Clock(hour: hour, minute: minute, text: String(match.0)), rest(text, match.0.count))
        }
        return nil
    }

    private static func rest(_ text: String, _ count: Int) -> String {
        text.dropFirst(count).trimmingCharacters(in: .whitespaces)
    }
}
