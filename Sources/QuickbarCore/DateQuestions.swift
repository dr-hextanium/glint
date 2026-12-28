import Foundation

/// Questions about days: how far apart they are, what comes a while after one, and which day one is.
extension DateParser {
    private enum Unit: String {
        case days, weeks, months, years, hours, minutes, workdays = "business days"
    }

    private static let units: [(String, Unit)] = [
        ("days", .days), ("weeks", .weeks), ("months", .months), ("years", .years), ("hours", .hours),
        ("minutes", .minutes), ("business days", .workdays), ("working days", .workdays), ("workdays", .workdays),
        ("weekdays", .workdays),
    ]

    private var reader: DayReader? {
        let parts = calendar.dateComponents([.year, .month, .day], from: now)
        return Day(parts.year ?? 0, parts.month ?? 0, parts.day ?? 0).map { DayReader(today: $0, locale: locale) }
    }

    /// `02/02/2008` alone, or two of them with a minus.
    func numericAnswer(_ input: String) -> Answer? {
        let text = Self.normalized(input)
        let parts = text.components(separatedBy: " - ")
        // `2184/10/12` is only a day next to one that nobody can take for a calculation.
        guard parts.count <= 2, parts.contains(where: Self.isNumericDay),
              parts.allSatisfy({ Self.isNumericDay($0) || $0.wholeMatch(of: /[0-9]{4}\/[0-9]{2}\/[0-9]{2}/) != nil })
        else { return nil }
        guard parts.count == 1 else { return dayAnswer(text, isOneWord: false) }
        guard let reader, let day = reader.read(text)?.fixed else { return nil }
        return dayAnswer(day, today: reader.today)
    }

    /// Only what no calculation looks like: `1/2/3` and `2400/12/10` stay arithmetic.
    private static func isNumericDay(_ text: String) -> Bool {
        guard (6...10).contains(text.utf8.count) else { return false }
        let parts = text.split { "/-.".contains($0) }
        let hasYear = parts.contains { $0.utf8.count == 4 }
        guard parts.count == 3 else { return false }
        return text.contains("/") ? hasDate(text) || parts[2].utf8.count == 4
            || hasYear && parts.contains { $0.first == "0" } : hasYear
    }

    /// `13/13/2026`, which someone may have meant as a day. `28/14/2000` divides by a round number.
    static func isImpossibleDay(_ text: String) -> Bool {
        guard text.utf8.count == 10, let match = text.wholeMatch(of: /([0-9]{2})\/([0-9]{2})\/([0-9]{4})/),
              let a = Int(match.1), let b = Int(match.2), let year = Int(match.3) else { return false }
        return (13...31).contains(a) && (13...31).contains(b) && (1900...2100).contains(year) && !year.isMultiple(of: 100)
    }

    func dayAnswer(_ input: String, isOneWord: Bool) -> Answer? {
        // `sqrt(` and `5 * 3` are not about days.
        guard !input.utf8.contains(where: { "()*^=$%_".utf8.contains($0) }) else { return nil }
        let text = Self.normalized(input)
        guard DayReader.mentionsDay(text.split(separator: " ")), let reader else { return nil }
        if isOneWord, !text.contains(where: { "+-".contains($0) }) { return nil }
        return calendarFact(text, reader) ?? age(text, reader) ?? shiftedDay(text, reader) ?? distance(text, reader)
            ?? namedDay(text, reader)
    }

    /// Without apostrophes, and with ` + ` and ` - ` around what is no part of a date.
    private static func normalized(_ input: String) -> String {
        var text = input
        if text.utf8.contains(where: { $0 >= 128 }) {
            for dash in ["\u{2212}", "\u{2013}"] { text = text.replacingOccurrences(of: dash, with: "-") }
            text = text.replacingOccurrences(of: "\u{2019}", with: "'")
        }
        text.removeAll { $0 == "'" }
        for (word, sign) in [(" plus ", " + "), (" minus ", " - ")] {
            text = text.replacingOccurrences(of: word, with: sign)
        }
        guard text.contains(where: { "+-".contains($0) }) else { return text }
        let letters = Array(text)
        var result = ""
        for (index, letter) in letters.enumerated() {
            // `2008-02-02`, not `02/02/2008-03/03/2026`.
            let word = letters[..<index].reversed().prefix { $0 != " " } + letters[index...].prefix { $0 != " " }
            let isInside = index > 0 && index + 1 < letters.count && !word.contains { "/.".contains($0) }
                && letters[index - 1].isNumber && letters[index + 1].isNumber
            result += letter == "+" || letter == "-" && !isInside ? " \(letter) " : String(letter)
        }
        // `twenty-first`
        return result.split(separator: " ").joined(separator: " ").replacingOccurrences(of: "ty - ", with: "ty-")
    }

    // MARK: Distance

    private struct Ends {
        var start: Day, end: Day
        var readAs: String
    }

    /// `days until march 3`, `02/02/08 - today`, `time between march 3 and june 5 in weeks`, `minutes until 5pm`.
    private func distance(_ input: String, _ reader: DayReader) -> Answer? {
        var body = Substring(input)
        var unit: Unit?
        for opening in ["how many more ", "how many ", "number of "] where body.hasPrefix(opening) { body = body.dropFirst(opening.count) }
        for (name, value) in Self.units where body.hasPrefix(name + " ") {
            unit = value
            body = body.dropFirst(name.count + 1)
            break
        }
        var isAsked = unit != nil
        if isAsked {
            for word in ["are there ", "are left ", "left ", "is it ", "has it been ", "ago was "] where body.hasPrefix(word) {
                body = word == "ago was " ? "since " + body.dropFirst(word.count) : body.dropFirst(word.count)
                break
            }
        } else {
            for (name, value) in Self.units {
                for word in [" in ", " as "] where body.hasSuffix(word + name) {
                    unit = value
                    body = body.dropLast(word.count + name.count)
                }
            }
            for opening in ["how long ago was ", "how long is it ", "how long has it been ", "how long ", "time ", "countdown "]
            where body.hasPrefix(opening) {
                isAsked = true
                body = opening == "how long ago was " ? "since " + body.dropFirst(opening.count) : body.dropFirst(opening.count)
                break
            }
        }
        for (name, value) in Self.units where body.hasPrefix("difference in \(name) between ") {
            unit = value
            isAsked = true
            body = body.dropFirst("difference in \(name) ".count)
        }
        // `difference between 3/4 and 1/2` is arithmetic.
        let isDifference = body.hasPrefix("difference between ")
        if isDifference { body = body.dropFirst("difference ".count) }

        for word in ["until ", "till ", "to ", "before ", "since "] where body.hasPrefix(word) {
            guard isAsked || word != "to " && word != "before " else { return nil }
            let isPast = word == "since "
            let text = String(body.dropFirst(word.count))
            let label = "\(unit?.rawValue ?? "time") \(isPast ? "since" : "until") "
            if let answer = clockDistance(text, isPast: isPast, unit, label) { return answer }
            guard let reading = reader.read(text),
                  let day = isPast ? reading.last(from: reader.today) : reading.next(from: reader.today),
                  // `days until` a day that is over
                  isPast ? day <= reader.today : day >= reader.today else { return nil }
            if unit == .hours || unit == .minutes {
                // `minutes until 2030` could be half past eight.
                guard text.utf8.count != 4 || DayReader.year(text[...]) == nil, let moment = moment(reading, day),
                      isPast ? moment <= wholeMinute : moment >= wholeMinute else { return nil }
                return elapsed(
                    from: min(moment, wholeMinute), to: max(moment, wholeMinute), unit,
                    readAs: label + (reading.isEnd ? "the end of " : "") + dateText(day, hasWeekday: true), note: nil)
            }
            return answer(
                Ends(start: min(day, reader.today), end: max(day, reader.today),
                     readAs: label + dateText(day, hasWeekday: true)), unit)
        }

        var separators = [" - ", " until ", " till ", " to "]
        let hasKeyword = body.hasPrefix("between ") || body.hasPrefix("from ")
        if body.hasPrefix("between ") { separators = [" and "] }
        if body.hasPrefix("from ") { separators.removeFirst() }
        if hasKeyword { body = body.dropFirst(body.hasPrefix("from ") ? 5 : 8) } else if isAsked { return nil }
        guard let separator = separators.first(where: body.contains) else { return nil }
        let parts = body.components(separatedBy: separator)
        let isUntil = separator == " until " || separator == " till "
        guard parts.count == 2 else { return nil }
        // `hours between now and 5pm`
        if separator != " - ", let isPast = parts[0] == "now" ? false : parts[1] == "now" ? true : nil,
           let answer = clockDistance(
               parts[isPast ? 0 : 1], isPast: isPast, unit, "\(unit?.rawValue ?? "time") \(isPast ? "since" : "until") ") {
            return answer
        }
        guard let first = reader.read(parts[0]), let last = reader.read(parts[1]),
              hasKeyword || !first.isPeriod && (!last.isPeriod || isUntil),
              !(first.isNumeric && last.isNumeric) || hasKeyword && !isDifference || isUntil,
              let (start, end) = separator == " - " ? subtracted(first, last, reader) : ordered(first, last, reader)
        else { return nil }
        if unit == .hours || unit == .minutes {
            guard let a = moment(first, start), let b = moment(last, end) else { return nil }
            func text(_ reading: DayReader.Reading, _ day: Day) -> String {
                reading.isNow ? timeText(now, calendar.timeZone) : (reading.isEnd ? "the end of " : "") + dateText(day)
            }
            let texts = [text(first, start), text(last, end)]
            return elapsed(
                from: min(a, b), to: max(a, b), unit,
                readAs: (a <= b ? texts : texts.reversed()).joined(separator: " to "), note: nil)
        }
        return answer(
            Ends(start: min(start, end), end: max(start, end),
                 readAs: "\(dateText(min(start, end))) to \(dateText(max(start, end)))"), unit)
    }

    /// The first day comes before the last, so `dec 20 to jan 5` ends in the next year.
    private func ordered(_ first: DayReader.Reading, _ last: DayReader.Reading, _ reader: DayReader) -> (Day, Day)? {
        let start: Day?
        if first.fixed == nil, let end = last.fixed {
            // `dec 20 and jan 5 2026`: the year counts for both.
            start = first.last(from: end)
        } else {
            start = first.isWeekday ? first.next(from: reader.today) : first.inYear(reader.today.year)
        }
        guard let start, let end = last.next(from: start) else { return nil }
        return (start, end)
    }

    /// `christmas - today` is about the next one and `today - christmas` about the latest. Two days without a year
    /// are in the same one, unless they are closer across the new year: `dec 20 - jan 5` could be both.
    private func subtracted(_ first: DayReader.Reading, _ last: DayReader.Reading, _ reader: DayReader) -> (Day, Day)? {
        if let a = first.fixed, let b = last.fixed { return (a, b) }
        if first.isRelative, let a = first.fixed { return last.last(from: a).map { (a, $0) } }
        if last.isRelative, let b = last.fixed { return first.next(from: b).map { ($0, b) } }
        let year = first.fixed?.year ?? last.fixed?.year
        // `02/02/2008 - 03/03` could mean the 03/03 of this year, or be half typed.
        guard year == nil || !first.isNumeric && !last.isNumeric,
              let a = first.inYear(year ?? reader.today.year), let b = last.inYear(year ?? reader.today.year),
              a.number - b.number <= 183 else { return nil }
        return (a, b)
    }

    private func answer(_ ends: Ends, _ unit: Unit?) -> Answer? {
        let days = ends.end.number - ends.start.number
        let numbers = NumberText(locale: locale)
        var note: String?
        var parts: [(Int, String)] = []
        switch unit {
        case .hours, .minutes:
            return nil
        case .workdays:
            parts = [(ends.start.workdays(until: ends.end), "business day")]
            note = "without holidays"
        case .days:
            parts = [(days, "day")]
        case .weeks:
            parts = [(days / 7, "week"), (days % 7, "day")]
        case nil, .months, .years:
            guard days > 0 || unit != nil else {
                return Answer(display: "same day", plain: "0", readAs: ends.readAs, note: nil)
            }
            let (months, rest) = ends.start.distance(to: ends.end)
            parts = unit == .months ? [(months, "month")] : [(months / 12, "year"), (months % 12, "month")]
            parts += [(rest / 7, "week"), (rest % 7, "day")]
            if days >= 7 { note = numbers.display(ExactNumber(Int128(days))) + " days" }
        }
        let shown = parts.filter { $0.0 != 0 }
        let isCount = shown.isEmpty || shown.count == 1 && shown[0].1.hasSuffix("day")
        let display = Self.text(shown.isEmpty ? [(0, parts[parts.count - 1].1)] : shown) { numbers.display(ExactNumber(Int128($0))) }
        let plain = isCount ? "\(shown.first?.0 ?? 0)" : Self.text(shown) { "\($0)" }
        return Answer(display: display, plain: plain, readAs: ends.readAs, note: note)
    }

    private static func text(_ parts: [(Int, String)], number: (Int) -> String) -> String {
        parts.map { "\(number($0.0)) \($0.1)\($0.0 == 1 ? "" : "s")" }.joined(separator: " ")
    }

    // MARK: Hours

    /// Where hours are counted from: midnight, the one after the day for `end of month`, or the minute it is.
    private func moment(_ reading: DayReader.Reading, _ day: Day) -> Date? {
        reading.isNow ? wholeMinute : reading.isEnd ? day.adding(days: 1).flatMap(midnight) : midnight(day)
    }

    /// Real hours: a day in spring has 23.
    private func elapsed(from start: Date, to end: Date, _ unit: Unit?, readAs: String, note: String?) -> Answer {
        let minutes = Int(end.timeIntervalSince(start) / 60)
        let parts = unit == .minutes ? [(minutes, "minute")] : [(minutes / 60, "hour"), (minutes % 60, "minute")]
        let shown = parts.contains { $0.0 != 0 } ? parts.filter { $0.0 != 0 } : [parts[0]]
        let numbers = NumberText(locale: locale)
        let hasChange = calendar.timeZone.secondsFromGMT(for: start) != calendar.timeZone.secondsFromGMT(for: end)
        let notes = [note, hasChange ? "the clocks change" : nil].compactMap(\.self)
        return Answer(
            display: Self.text(shown) { numbers.display(ExactNumber(Int128($0))) }, plain: Self.text(shown) { "\($0)" },
            readAs: readAs, note: notes.isEmpty ? nil : notes.joined(separator: ", "))
    }

    private func midnight(_ day: Day) -> Date? {
        calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day)).map(calendar.startOfDay)
    }

    /// Without the seconds, which no clock in the bar shows.
    private var wholeMinute: Date { Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 60).rounded(.down) * 60) }

    /// `time until 5pm`: the next one, which can be tomorrow.
    private func clockDistance(_ text: String, isPast: Bool, _ unit: Unit?, _ label: String) -> Answer? {
        guard unit == nil || unit == .hours || unit == .minutes,
              let (clock, rest) = Clock.prefix(of: text, allowsPoint: true), rest.isEmpty else { return nil }
        for offset in [0, isPast ? -1 : 1] {
            guard let day = calendar.date(byAdding: .day, value: offset, to: now), let moment = date(clock, on: day, calendar)
            else { return nil }
            guard isPast ? moment <= wholeMinute : moment > wholeMinute else { continue }
            return elapsed(
                from: min(moment, wholeMinute), to: max(moment, wholeMinute), unit,
                readAs: label + timeText(moment, calendar.timeZone), note: offset == 0 ? nil : isPast ? "yesterday" : "tomorrow")
        }
        return nil
    }

    // MARK: Shifts

    /// `45 days from now`, `3 weeks before june 1`, `today + 2 weeks - 3 days`, `1 year 2 months ago`, `in a week`.
    private func shiftedDay(_ text: String, _ reader: DayReader) -> Answer? {
        var start = "today"
        var steps: [(span: DateSpan, text: String, sign: Int)] = []
        func add(_ text: some StringProtocol, _ sign: Int) -> Bool {
            guard let span = DateSpan(String(text)), !span.hasTime else { return false }
            steps.append((span, String(text), sign))
            return true
        }
        if text.hasSuffix(" ago") {
            guard add(text.dropLast(4), -1) else { return nil }
        } else if text.hasPrefix("in ") {
            guard add(text.dropFirst(3), 1) else { return nil }
        } else if text.contains(" + ") || text.contains(" - ") {
            var words = text.split(separator: " ")[...]
            start = words.prefix { $0 != "+" && $0 != "-" }.joined(separator: " ")
            words = words.drop { $0 != "+" && $0 != "-" }
            while let sign = words.popFirst() {
                let amount = words.prefix { $0 != "+" && $0 != "-" }
                guard add(amount.joined(separator: " "), sign == "-" ? -1 : 1) else { return nil }
                words = words.dropFirst(amount.count)
            }
        } else {
            for (word, sign) in [(" from ", 1), (" after ", 1), (" before ", -1)] {
                guard let range = text.range(of: word) else { continue }
                guard add(text[..<range.lowerBound], sign) else { return nil }
                start = String(text[range.upperBound...])
                break
            }
        }
        guard !steps.isEmpty, let reading = reader.read(start), !reading.isPeriod,
              let first = reading.next(from: reader.today) else { return nil }
        var day = first
        var notes: [String] = []
        for (span, _, sign) in steps {
            guard let month = day.adding(months: span.months * sign), let end = month.adding(days: span.days * sign)?
                .adding(workdays: span.workdays * sign) else { return nil }
            if month.day != day.day { notes.append(span.days == 0 ? "last day of the month" : "from \(dateText(month))") }
            if span.workdays > 0 { notes.append("without holidays") }
            day = end
        }
        // Only the last step says what the answer is.
        if steps.count > 1 { notes.removeAll { $0 == "last day of the month" && day.adding(days: 1)?.day != 1 } }
        return Answer(
            display: dateText(day, hasWeekday: true), plain: dateText(day),
            readAs: dateText(first) + steps.map { " \($0.sign < 0 ? "-" : "+") \($0.text)" }.joined(),
            note: notes.isEmpty ? nil : notes.joined(separator: ", "))
    }

    // MARK: Ages

    /// `age 02/02/2008`, `how old is someone born on march 3 1990`
    private func age(_ text: String, _ reader: DayReader) -> Answer? {
        let openings = [
            "age of someone born ", "how old is someone born ", "how old is someone if born ", "how old am i if i was born ",
            "how old am i if born ", "age of ", "age ", "born ",
        ]
        guard let opening = openings.first(where: text.hasPrefix) else { return nil }
        var rest = text.dropFirst(opening.count)
        for word in ["on ", "in "] where rest.hasPrefix(word) { rest = rest.dropFirst(3) }
        // Nobody is born in the future, so `born 02/02/40` was in 1940.
        guard let reading = reader.read(rest, yearsAhead: 0), !reading.isPeriod, !reading.isRelative,
              let birth = reading.fixed, birth <= reader.today else { return nil }
        let years = birth.distance(to: reader.today).months / 12 + 1
        guard let birthday = birth.adding(months: years * 12), let answer = answer(
            Ends(start: birth, end: reader.today, readAs: "age, born \(dateText(birth))"), nil) else { return nil }
        let days = NumberText(locale: locale).display(ExactNumber(Int128(birthday.number - reader.today.number)))
        return Answer(
            display: answer.display, plain: answer.plain, readAs: answer.readAs,
            note: "turns \(years) in \(days) day\(days == "1" ? "" : "s")")
    }

    // MARK: One day

    /// `march 3 2027`, `when is easter`, `what day was july 4`, `what day is 45 days from now`
    private func namedDay(_ text: String, _ reader: DayReader) -> Answer? {
        var body = Substring(text)
        var isPast = false
        var isAsked = false
        for (opening, past) in [
            ("when is ", false), ("whens ", false), ("when was ", true), ("what day is it ", false), ("what day was it ", true),
            ("what day will it be ", false), ("what date will it be ", false), ("what will the date be ", false),
            ("what day is ", false), ("what day was ", true), ("what day will ", false), ("what weekday is ", false),
            ("what weekday was ", true), ("what day of the week is ", false), ("what day of the week was ", true),
            ("what day of week is ", false), ("what day of week was ", true), ("day of the week of ", false),
            ("day of the week ", false), ("day of week of ", false), ("day of week ", false), ("weekday of ", false),
            ("date ", false), ("what date is ", false), ("what date was ", true),
        ] where body.hasPrefix(opening) {
            body = body.dropFirst(opening.count)
            if opening == "what day will " {
                guard body.hasSuffix(" be") else { return nil }
                body = body.dropLast(3)
            }
            (isPast, isAsked) = (past, true)
            break
        }
        guard let reading = reader.read(body), !reading.isPeriod else { return isAsked ? shiftedDay(String(body), reader) : nil }
        guard isAsked || !reading.isNumeric,
              let day = isPast ? reading.last(from: reader.today) : reading.next(from: reader.today) else { return nil }
        return dayAnswer(day, today: reader.today)
    }

    private func dayAnswer(_ day: Day, today: Day) -> Answer {
        let days = day.number - today.number
        let count = Self.text([(abs(days), "day")]) { NumberText(locale: locale).display(ExactNumber(Int128($0))) }
        return Answer(
            display: dateText(day, hasWeekday: true), plain: dateText(day), readAs: "day of \(dateText(day))",
            note: days == 0 ? "today" : days > 0 ? "in \(count)" : "\(count) ago")
    }

    /// `days in february 2028`, `days left in the year`, `week number`, `day of the year`, `is 2028 a leap year`.
    private func calendarFact(_ text: String, _ reader: DayReader) -> Answer? {
        let today = reader.today
        if ["date", "date today", "todays date", "current date", "what day is it", "what day is it today", "what day is today",
            "what date is it", "what date is it today", "what date is today"].contains(text) {
            return dayAnswer(today, today: today)
        }
        for opening in ["is ", "was "] where text.hasPrefix(opening) && text.hasSuffix(" a leap year") {
            let name = text.dropLast(" a leap year".count).dropFirst(opening.count)
            guard let year = DayReader.year(name) ?? ["this year": 0, "next year": 1, "last year": -1][name]
                .map({ today.year + $0 }), year >= 1900 else { return nil }
            let isLeap = Day.isLeap(year)
            return Answer(
                display: isLeap ? "Yes" : "No", plain: isLeap ? "Yes" : "No", readAs: "leap year \(year)",
                note: isLeap ? "366 days" : "365 days")
        }
        for opening in ["what week is ", "what week was ", "what week number is ", "week number of ", "week number for ",
                        "week number ", "calendar week of ", "week of ", "week number", "current week"]
        where text.hasPrefix(opening) {
            guard let day = day(after: opening, in: text, reader), let (year, week) = day.isoWeek else { return nil }
            return Answer(
                display: "Week \(week)", plain: "\(week)", readAs: "week of \(dateText(day, hasWeekday: true))",
                note: year == day.year ? "ISO week" : "ISO week of \(year)")
        }
        for opening in ["what day of the year is ", "what day of the year was ", "day of the year of ", "day of the year ",
                        "day of year of ", "day of year ",
                        "day of the year", "day of year"] where text.hasPrefix(opening) {
            guard let day = day(after: opening, in: text, reader) else { return nil }
            return Answer(
                display: "Day \(day.dayOfYear)", plain: "\(day.dayOfYear)", readAs: "day of the year, \(dateText(day))",
                note: "of \(Day.isLeap(day.year) ? 366 : 365)")
        }
        return daysInPeriod(text, reader)
    }

    /// Today when nothing follows.
    private func day(after opening: String, in text: String, _ reader: DayReader) -> Day? {
        let rest = text.dropFirst(opening.count)
        if rest.isEmpty || rest == "it" || rest == "this" || rest == "it today" { return reader.today }
        guard opening.hasSuffix(" "), let reading = reader.read(rest), !reading.isPeriod else { return nil }
        return opening.contains("was") ? reading.last(from: reader.today) : reading.next(from: reader.today)
    }

    private func daysInPeriod(_ text: String, _ reader: DayReader) -> Answer? {
        var body = Substring(text)
        if body.hasPrefix("how many ") { body = body.dropFirst("how many ".count) }
        guard let (name, unit) = Self.units.first(where: { body.hasPrefix($0.0 + " ") }), unit == .days || unit == .workdays
            || unit == .weeks else { return nil }
        body = body.dropFirst(name.count + 1)
        let isLeft = ["are left in ", "are left ", "left in ", "left ", "remaining in ", "remaining "].first(where: body.hasPrefix)
        guard let opening = isLeft ?? ["are there in ", "are in ", "in "].first(where: body.hasPrefix) else { return nil }
        let words = body.dropFirst(opening.count).split(separator: " ")
        // `days in year` is a conversion of units.
        guard words.count > 1 || isLeft != nil || !["month", "year"].contains(words.first ?? ""),
              let found = reader.period(words[...], in: reader.today.year) else { return nil }
        var period = (first: found.first, last: found.last)
        // `days in february` is about the next one, but this month is not over.
        if found.isYearly, period.last < reader.today {
            guard let next = reader.period(words[...], in: reader.today.year + 1) else { return nil }
            period = (next.first, next.last)
        }
        if isLeft != nil {
            guard period.first <= reader.today, reader.today <= period.last else { return nil }
            return answer(
                Ends(start: reader.today, end: period.last,
                     readAs: "\(unit.rawValue) until \(dateText(period.last, hasWeekday: true))"), unit)
        }
        // The first day counts here.
        guard unit != .weeks, let before = period.first.adding(days: -1) else { return nil }
        return answer(
            Ends(start: before, end: period.last,
                 readAs: "\(unit.rawValue) from \(dateText(period.first)) to \(dateText(period.last))"), unit)
    }

    // MARK: Text

    /// `Tue, Feb 2, 2027`, as the locale writes it.
    private func dateText(_ day: Day, hasWeekday: Bool = false) -> String {
        let zone = TimeZone.gmt
        var gregorian = calendar
        gregorian.timeZone = zone
        let noon = Date(timeIntervalSince1970: Double(day.number) * 86400 + 43200)
        guard hasWeekday else {
            var style = Date.FormatStyle(date: .abbreviated, time: .omitted).locale(locale)
            style.calendar = gregorian
            style.timeZone = zone
            return noon.formatted(style)
        }
        let style = Date.FormatStyle(locale: locale, calendar: gregorian, timeZone: zone)
        return noon.formatted(style.weekday(.abbreviated).day().month(.abbreviated).year())
    }
}
