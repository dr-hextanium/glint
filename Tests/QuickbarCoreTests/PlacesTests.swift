import Foundation
import Testing
@testable import QuickbarCore

struct PlacesTests {
    // 2026-01-15 and 2026-07-15
    private let winter = Date(timeIntervalSince1970: 1_768_478_400)
    private let summer = Date(timeIntervalSince1970: 1_784_116_800)

    private func zone(_ name: String, region: String = "US") -> String? {
        Place.named(name, at: winter, region: region)?.zone.identifier
    }

    @Test(arguments: [
        ("paris", "Europe/Paris"), ("tokyo", "Asia/Tokyo"), ("new york", "America/New_York"),
        ("sao paulo", "America/Sao_Paulo"), ("mumbai", "Asia/Kolkata"), ("kathmandu", "Asia/Kathmandu"),
        ("nairobi", "Africa/Nairobi"), ("honolulu", "Pacific/Honolulu"), ("auckland", "Pacific/Auckland"),
        ("dar es salaam", "Africa/Dar_es_Salaam"), ("ho chi minh city", "Asia/Ho_Chi_Minh"),
        ("cologne", "Europe/Berlin"), ("seville", "Europe/Madrid"), ("mecca", "Asia/Riyadh"),
        ("bangalore", "Asia/Kolkata"), ("frankfurt", "Europe/Berlin"), ("nice", "Europe/Paris"),
        ("santorini", "Europe/Athens"), ("zermatt", "Europe/Zurich"), ("bali", "Asia/Makassar"),
    ])
    func cities(name: String, identifier: String) {
        #expect(zone(name) == identifier)
    }

    @Test(arguments: [
        ("japan", "Asia/Tokyo"), ("czech republic", "Europe/Prague"), ("czechia", "Europe/Prague"),
        ("netherlands", "Europe/Amsterdam"), ("the netherlands", "Europe/Amsterdam"),
        ("cote d'ivoire", "Africa/Abidjan"), ("israel", "Asia/Jerusalem"), ("vatican city", "Europe/Vatican"),
        ("bermuda", "Atlantic/Bermuda"), ("seychelles", "Indian/Mahe"), ("libya", "Africa/Tripoli"),
        ("liberia", "Africa/Monrovia"), ("montserrat", "America/Montserrat"), ("singapore", "Asia/Singapore"),
        ("luxembourg", "Europe/Luxembourg"), ("palestine", "Asia/Hebron"),
    ])
    func countries(name: String, identifier: String) {
        #expect(zone(name) == identifier)
    }

    @Test(arguments: [
        ("São Paulo", "sao paulo"), ("zürich", "zurich"), ("KÖLN", "cologne"),
        ("koeln", "cologne"), ("Malmö", "malmo"), ("aarhus", "Århus"), ("arhus", "Århus"), ("malmoe", "Malmö"),
        ("tromsoe", "Tromsø"), ("aalesund", "Ålesund"), ("goeteborg", "Göteborg"), ("muenchen", "München"),
        ("zuerich", "Zürich"), ("kitzbuehel", "Kitzbühel"),
        ("reykjavík", "reykjavik"), ("łódź", "lodz"), ("aix en provence", "aix-en-provence"), ("xian", "xi'an"),
        ("xi’an", "xi'an"), ("st petersburg", "saint petersburg"), ("st. petersburg", "saint petersburg"),
        ("u.k.", "uk"), ("córdoba", "cordoba"), ("bogotá", "bogota"),
    ])
    func spellings(name: String, same: String) {
        #expect(zone(same) != nil)
        #expect(zone(name) == zone(same))
    }

    /// The best known of several, with where it is, or the one in the region of the user.
    @Test(arguments: [
        ("barcelona", "US", "Europe/Madrid", "Barcelona, Spain"),
        ("barcelona", "VE", "America/Caracas", "Barcelona, Venezuela"),
        ("victoria", "US", "America/Vancouver", "Victoria, British Columbia"),
        ("queenstown", "US", "Pacific/Auckland", "Queenstown, New Zealand"),
        ("pasadena", "US", "America/Los_Angeles", "Pasadena, California"),
        ("brest", "BY", "Europe/Minsk", "Brest, Belarus"),
        ("st. louis", "US", "America/Chicago", "St. Louis, Missouri"),
        ("st. john's", "US", "America/St_Johns", "St. John's, Newfoundland"),
        ("odessa", "US", "Europe/Kiev", "Odessa, Ukraine"),
    ])
    func sharedNames(name: String, region: String, identifier: String, fullName: String) throws {
        let place = try #require(Place.named(name, at: winter, region: region))
        let expected = try #require(TimeZone(identifier: identifier))
        #expect(place.zone.secondsFromGMT(for: winter) == expected.secondsFromGMT(for: winter))
        #expect(place.zone.secondsFromGMT(for: summer) == expected.secondsFromGMT(for: summer))
        #expect(place.fullName == fullName)
    }

    /// Sections of cities and counties have these names too, and are better known than the towns.
    @Test(arguments: [
        ("hollywood", "GB", "America/Los_Angeles", "Hollywood, California"),
        ("chelsea", "GB", "Europe/London", "Chelsea, London"),
        ("chelsea", "US", "America/New_York", "Chelsea, New York"),
        ("palermo", "AR", "America/Argentina/Buenos_Aires", "Palermo, Buenos Aires"),
        ("copacabana", "US", "America/Sao_Paulo", "Copacabana, Rio de Janeiro"),
        ("new brunswick", "CA", "America/Moncton", "New Brunswick, Canada"),
        ("new brunswick", "US", "America/New_York", "New Brunswick, New Jersey"),
        ("cornwall", "GB", "Europe/London", "Cornwall, England"),
        ("cornwall", "CA", "America/Toronto", "Cornwall, Ontario"),
        ("surrey", "CA", "America/Vancouver", "Surrey, British Columbia"),
        ("norfolk", "GB", "Europe/London", "Norfolk, England"),
        ("camden", "GB", "Europe/London", "Camden, London"),
        ("camden", "US", "America/New_York", "Camden, New Jersey"),
        ("camden", "AU", "Australia/Sydney", "Camden, Sydney"),
        ("newport", "GB", "Europe/London", "Newport, Wales"),
        ("newport", "US", "America/New_York", "Newport, Rhode Island"),
        ("hampton", "GB", "Europe/London", "Hampton, London"),
        ("hampton", "US", "America/New_York", "Hampton, Virginia"),
        ("annandale", "AU", "Australia/Sydney", "Annandale, Sydney"),
        ("kingston", "US", "America/Jamaica", "Kingston, Jamaica"),
        ("kingston", "CA", "America/Toronto", "Kingston, Ontario"),
        ("durham", "GB", "Europe/London", "Durham, England"),
        ("durham", "US", "America/New_York", "Durham, North Carolina"),
        ("durham", "DE", "Europe/London", "Durham, England"),
        ("windsor", "GB", "Europe/London", "Windsor, England"),
        ("windsor", "AU", "Europe/London", "Windsor, England"),
        ("windsor", "CA", "America/Toronto", "Windsor, Ontario"),
        ("windsor", "US", "America/Toronto", "Windsor, Ontario"),
        // From the index, not from a table. Always with the state or province in the US and Canada.
        ("carmel", "US", "America/New_York", "Carmel, Indiana"),
        ("seattle", "US", "America/Los_Angeles", "Seattle, Washington"),
        ("calgary", "GB", "America/Edmonton", "Calgary, Alberta"),
        ("manhattan", "US", "America/New_York", "Manhattan, New York"),
        ("venice", "US", "Europe/Rome", "Venice, Italy"),
        ("bali", "US", "Asia/Makassar", "Bali, Indonesia"),
        ("montana", "US", "America/Denver", "Montana, US state"),
    ])
    func saysWhichOne(name: String, region: String, identifier: String, fullName: String) throws {
        try sharedNames(name: name, region: region, identifier: identifier, fullName: fullName)
    }

    @Test func noDetailWithoutANamesake() throws {
        for name in ["tokyo", "reykjavik", "japan", "santorini", "new york", "los angeles", "chicago", "toronto"] {
            #expect(try #require(Place.named(name, at: winter, region: "US")).fullName == nil, "\(name)")
        }
    }

    @Test(arguments: [
        ("acapulco", "America/Mexico_City"), ("quebec city", "America/Toronto"), ("québec city", "America/Toronto"),
        ("rio", "America/Sao_Paulo"), ("british columbia", "America/Vancouver"), ("alberta", "America/Edmonton"),
        ("saskatchewan", "America/Regina"), ("manitoba", "America/Winnipeg"), ("ontario", "America/Toronto"),
        ("quebec", "America/Toronto"), ("nova scotia", "America/Halifax"), ("newfoundland", "America/St_Johns"),
        ("newfoundland and labrador", "America/St_Johns"), ("prince edward island", "America/Halifax"),
        ("yukon", "America/Whitehorse"), ("northwest territories", "America/Edmonton"),
        ("queensland", "Australia/Brisbane"), ("new south wales", "Australia/Sydney"),
        ("tasmania", "Australia/Hobart"), ("south australia", "Australia/Adelaide"),
        ("western australia", "Australia/Perth"), ("northern territory", "Australia/Darwin"),
        ("australian capital territory", "Australia/Sydney"),
    ])
    func provincesAndShortNames(name: String, identifier: String) throws {
        let expected = try #require(TimeZone(identifier: identifier))
        for day in [winter, summer] {
            let place = try #require(Place.named(name, at: day, region: "US"), "\(name)")
            #expect(place.zone.secondsFromGMT(for: day) == expected.secondsFromGMT(for: day), "\(name)")
        }
        // Three time zones.
        #expect(zone("nunavut") == nil)
    }

    /// People there keep the time of Israel or of Palestine, so it has a time only while they are the same.
    @Test func eastJerusalemNeedsBothClocksToAgree() throws {
        func answer(_ input: String, _ day: String) throws -> Answer? {
            DateParser(now: try Date(day, strategy: .iso8601), timeZone: .gmt, locale: Locale(identifier: "en_US"))
                .answer(input)
        }
        #expect(try answer("time in east jerusalem", "2026-01-15T12:00:00Z")?.display == "2:00 PM")
        #expect(try answer("time in east jerusalem", "2026-07-15T12:00:00Z")?.display == "3:00 PM")
        // Israel changed on 27 March 2026, Palestine on the 28th.
        for input in ["time in east jerusalem", "5pm east jerusalem", "5pm in east jerusalem",
                      "time difference between east jerusalem and london"] {
            #expect(try answer(input, "2026-03-27T12:00:00Z") == nil, "\(input)")
            #expect(try answer(input, "2026-01-15T12:00:00Z") != nil, "\(input)")
        }
        #expect(try answer("time in jerusalem", "2026-03-27T12:00:00Z")?.display == "3:00 PM")
        // A part of East Jerusalem.
        #expect(try answer("time in shu'fat", "2026-01-15T12:00:00Z")?.display == "2:00 PM")
        #expect(try answer("time in shu'fat", "2026-03-27T12:00:00Z") == nil)
    }

    /// Xinjiang lives by Beijing time and by its own, two hours apart, so the whole region has no answer.
    @Test func xinjiangHasTwoClocks() {
        for name in ["urumqi", "Ürümqi", "kashgar", "hami", "turpan", "korla", "karamay", "shihezi", "artux",
                     "ghulja", "changji", "tacheng", "tumxuk"] {
            for day in [winter, summer] {
                #expect(Place.named(name, at: day, region: "US")?.isValid(at: day) != true, "\(name)")
            }
        }
        let parser = DateParser(now: winter, timeZone: .gmt, locale: Locale(identifier: "en_US"))
        for input in ["time in urumqi", "5pm urumqi", "time difference between urumqi and london"] {
            #expect(parser.answer(input) == nil, "\(input)")
        }
        for name in ["beijing", "shanghai", "lhasa", "lanzhou"] {
            #expect(Place.named(name, at: winter, region: "US")?.isValid(at: winter) == true, "\(name)")
        }
    }

    /// Larger places have these names too, but nobody means them.
    @Test func famousPlacesWinOverNamesakes() {
        #expect(zone("goa") == "Asia/Kolkata")
        #expect(zone("nara") == "Asia/Tokyo")
        #expect(zone("medina") == "Asia/Riyadh")
    }

    @Test(arguments: [
        "", " ", "xyzzy", "springfield", "arlington", "usa", "canada", "florida", "tennessee", "paris, texas",
        "best", "date", "reading", "save", "hit", "man", "of", "|", "paris|1", "geonames", "москва",
        String(repeating: "a", count: 500),
    ])
    func unknownOrUnclear(name: String) {
        #expect(zone(name) == nil)
    }

    @Test func fileIsSoundAndSorted() throws {
        let index = try #require(PlaceIndex.load())
        let names = index.names
        #expect(names.count > 15_000)
        let keys = names.map { Array(Place.key($0).utf8) }
        #expect(zip(keys, keys.dropFirst()).allSatisfy { $0.lexicographicallyPrecedes($1) })
        #expect(index.zones.allSatisfy { TimeZone(identifier: $0) != nil })
        #expect(names.allSatisfy { index.place(Place.key($0))?.name == $0 })
        let size = try #require(try PlaceIndex.file?.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(size < 350_000)
        #expect(index.source.contains("GeoNames") && index.source.contains("CC BY 4.0"))
    }

    /// Every zone in the tables of Places.swift exists, and every name there can be reached.
    @Test func tablesAreSound() {
        for name in Place.ownNames {
            #expect(name == Place.key(name), "\(name)")
            #expect(Place.named(name, at: winter, region: "") != nil, "\(name)")
        }
    }

    @Test func loadingIsFast() {
        let time = ContinuousClock().measure {
            #expect(PlaceIndex.load()?.place("tokyo") != nil)
        }
        #expect(time < .milliseconds(50))
    }
}
