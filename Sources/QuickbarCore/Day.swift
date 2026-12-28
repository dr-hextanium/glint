import Foundation

/// A day of the Gregorian calendar, without a time or a zone, so that summer time cannot change a count.
struct Day: Comparable {
    /// Days since January 1, 1970.
    let number: Int
    let year: Int, month: Int, day: Int

    /// Nil for days that do not exist, and before 1900, when calendars differ too much between countries.
    init?(_ year: Int, _ month: Int, _ day: Int) {
        guard (1900...9999).contains(year), (1...12).contains(month),
              (1...Self.length(ofMonth: month, in: year)).contains(day) else { return nil }
        (self.year, self.month, self.day) = (year, month, day)
        // Years start in March here, so that February 29 is the last day of one.
        let shifted = month > 2 ? year : year - 1
        let dayOfYear = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
        number = shifted * 365 + shifted / 4 - shifted / 100 + shifted / 400 + dayOfYear - 719_468
    }

    init?(number: Int) {
        guard (-25_567...2_932_896).contains(number) else { return nil }
        let days = number + 719_468
        let inEra = days % 146_097
        let yearOfEra = (inEra - inEra / 1460 + inEra / 36_524 - inEra / 146_096) / 365
        let dayOfYear = inEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let month = (5 * dayOfYear + 2) / 153
        self.init(
            days / 146_097 * 400 + yearOfEra + (month > 9 ? 1 : 0), month > 9 ? month - 9 : month + 3,
            dayOfYear - (153 * month + 2) / 5 + 1)
    }

    static func < (a: Day, b: Day) -> Bool { a.number < b.number }
    static func == (a: Day, b: Day) -> Bool { a.number == b.number }

    static func isLeap(_ year: Int) -> Bool {
        year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
    }

    static func length(ofMonth month: Int, in year: Int) -> Int {
        month == 2 ? (isLeap(year) ? 29 : 28) : [4, 6, 9, 11].contains(month) ? 30 : 31
    }

    /// Monday is 0.
    var weekday: Int { Self.modulo(number + 3, 7) }
    var dayOfYear: Int { number - (Day(year, 1, 1)?.number ?? number) + 1 }

    /// The week belongs to the year that has its Thursday.
    var isoWeek: (year: Int, week: Int)? {
        Day(number: number - weekday + 3).map { ($0.year, ($0.dayOfYear - 1) / 7 + 1) }
    }

    func adding(days: Int) -> Day? { Day(number: number + days) }

    /// The last day of the month when that one is too short.
    func adding(months: Int) -> Day? {
        let total = year * 12 + month - 1 + months
        guard total > 0 else { return nil }
        let (year, month) = (total / 12, total % 12 + 1)
        return Day(year, month, min(day, Self.length(ofMonth: month, in: year)))
    }

    /// Whole months, and the days that are left after them.
    func distance(to later: Day) -> (months: Int, days: Int) {
        var months = (later.year - year) * 12 + later.month - month
        if let end = adding(months: months), end > later { months -= 1 }
        return (months, later.number - (adding(months: months)?.number ?? later.number))
    }

    /// Mondays to Fridays after this day, up to and with `end`.
    func workdays(until end: Day) -> Int {
        // Those since a Monday long ago.
        func count(_ day: Day) -> Int { (day.number + 70_003) / 7 * 5 + min(day.weekday + 1, 5) }
        return count(end) - count(self)
    }

    func adding(workdays: Int) -> Day? {
        let step = workdays < 0 ? -1 : 1
        var day = self
        // From a weekend it counts like from the Friday before it, or backwards from the Monday after it.
        while day.weekday > 4 {
            guard workdays != 0, let next = day.adding(days: -step) else { return workdays == 0 ? self : nil }
            day = next
        }
        guard var day = day.adding(days: workdays / 5 * 7) else { return nil }
        var left = abs(workdays % 5)
        while left > 0 {
            guard let next = day.adding(days: step) else { return nil }
            day = next
            if day.weekday < 5 { left -= 1 }
        }
        return day
    }

    static func modulo(_ value: Int, _ size: Int) -> Int { (value % size + size) % size }
}
