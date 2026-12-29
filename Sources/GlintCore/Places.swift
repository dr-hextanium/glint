import Foundation

/// A time zone by the name of a place or an abbreviation.
struct Place {
    let name: String
    let zone: TimeZone
    /// `EST` is only right while the zone is that far from GMT.
    var fixedOffset: Int?
    /// `San Jose, California`, for a name that several places have.
    var fullName: String?
    /// Where two time zones are in use side by side. The place has a time only while they are the same.
    var otherZone: TimeZone?

    func isValid(at date: Date) -> Bool {
        let offset = zone.secondsFromGMT(for: date)
        return offset == fixedOffset ?? offset && offset == otherZone?.secondsFromGMT(for: date) ?? offset
    }

    /// Nil for unknown places. Of several with one name it is the best known, or the one in `region`.
    static func named(_ text: String, at date: Date, region: String) -> Place? {
        let name = key(text.trimmingCharacters(in: .whitespaces))
        guard !name.isEmpty, name.utf8.count < 40 else { return nil }
        // Its people keep the time of Israel or of Palestine. Shu'fat is a part of it.
        if let title = ["east jerusalem": "East Jerusalem", "shufat": "Shu'fat"][name],
           let zone = TimeZone(identifier: "Asia/Jerusalem"), let other = TimeZone(identifier: "Asia/Hebron") {
            return Place(name: title, zone: zone, otherZone: other)
        }
        if let (identifier, hours) = abbreviations[name], let zone = TimeZone(identifier: identifier) {
            return Place(name: name.uppercased(), zone: zone, fixedOffset: hours.map { Int($0 * 3600) })
        }
        if let (title, identifier) = nicknames[name], let zone = TimeZone(identifier: identifier) {
            return Place(name: title, zone: zone)
        }
        if let (title, options) = shared[name],
           let option = options.first(where: { $0.region == region }) ?? options.first,
           let zone = TimeZone(identifier: option.zone) {
            return Place(name: title, zone: zone, fullName: "\(title), \(option.detail)")
        }
        guard !severalZones.contains(name), let found = index?.place(name),
              let zone = TimeZone(identifier: found.zone) else { return nil }
        // Xinjiang has its own time, but Beijing time is the official one and as common.
        let other = found.zone == "Asia/Urumqi" ? TimeZone(identifier: "Asia/Shanghai") : nil
        return Place(
            name: found.name, zone: zone, fullName: found.detail.map { "\(found.name), \($0)" }, otherZone: other)
    }

    /// The form names are compared in: `são-paulo` is `sao paulo`, `St. John's` is `saint johns`.
    /// Same as `key` in Scripts/make-places.py.
    static func key(_ text: String) -> String {
        var letters: [UInt8] = []
        var ascii = text
        if text.utf8.contains(where: { $0 >= 128 }) {
            ascii = text.applyingTransform(StringTransform("Latin-ASCII"), reverse: false) ?? text
        }
        for letter in ascii.lowercased().utf8 where letter != UInt8(ascii: "'") && letter != UInt8(ascii: ".") {
            letters.append(letter == UInt8(ascii: "-") ? UInt8(ascii: " ") : letter)
        }
        let key = String(decoding: letters, as: UTF8.self)
        return key.hasPrefix("st ") ? "saint " + key.dropFirst(3) : key
    }

    /// Cities and countries, loaded when first needed.
    private static let index = PlaceIndex.load()

    /// For the tests.
    static var ownNames: [String] { Array(abbreviations.keys) + Array(nicknames.keys) + Array(shared.keys) }

    private static let abbreviations: [String: (String, Double?)] = [
        "utc": ("UTC", 0), "gmt": ("UTC", 0),
        "est": ("America/New_York", -5), "edt": ("America/New_York", -4), "et": ("America/New_York", nil),
        "cst": ("America/Chicago", -6), "cdt": ("America/Chicago", -5), "ct": ("America/Chicago", nil),
        "mst": ("America/Denver", -7), "mdt": ("America/Denver", -6), "mt": ("America/Denver", nil),
        "pst": ("America/Los_Angeles", -8), "pdt": ("America/Los_Angeles", -7),
        "pt": ("America/Los_Angeles", nil),
        "bst": ("Europe/London", 1), "cet": ("Europe/Paris", 1), "cest": ("Europe/Paris", 2),
        "jst": ("Asia/Tokyo", 9),
    ]

    private static let nicknames: [String: (String, String)] = [
        "nyc": ("New York", "America/New_York"), "new york city": ("New York", "America/New_York"),
        "la": ("Los Angeles", "America/Los_Angeles"), "sf": ("San Francisco", "America/Los_Angeles"),
        "dc": ("Washington, DC", "America/New_York"), "uk": ("UK", "Europe/London"),
        "england": ("England", "Europe/London"), "uae": ("UAE", "Asia/Dubai"),
        "hawaii": ("Hawaii", "Pacific/Honolulu"), "california": ("California", "America/Los_Angeles"),
        "scotland": ("Scotland", "Europe/London"), "wales": ("Wales", "Europe/London"),
        "washington dc": ("Washington, DC", "America/New_York"),
        "rio": ("Rio de Janeiro", "America/Sao_Paulo"), "acapulco": ("Acapulco", "America/Mexico_City"),
        "quebec city": ("Quebec City", "America/Toronto"),
    ].merging(states) { first, _ in first }.merging(resorts) { first, _ in first }

    /// Islands, regions and small towns that travelers ask for. Too small for the list of cities, or not a city.
    private static let resorts = titles([
        ("Europe/Athens", "Santorini, Mykonos, Crete, Naxos, Paros, Zakynthos, Kefalonia, Meteora"),
        ("Europe/Rome", "Amalfi, Sorrento, Positano, Capri, Sicily, Sardinia, Cinque Terre, Lake Como"),
        ("Europe/Zurich", "Zermatt, Interlaken, St. Moritz, Davos, Gstaad, Verbier, Grindelwald"),
        ("Europe/Paris", "Chamonix, Saint-Tropez, Corsica, Courchevel, Provence, Normandy"),
        ("Europe/Vienna", "Kitzbuhel, Kitzbuehel, Hallstatt"),
        ("Europe/Madrid", "Mallorca, Majorca, Menorca, Andalusia, Catalonia"),
        ("Atlantic/Canary", "Tenerife, Gran Canaria, Lanzarote, Fuerteventura, Canary Islands"),
        ("Atlantic/Madeira", "Madeira"), ("Atlantic/Azores", "Azores"), ("Europe/Lisbon", "Algarve, Sintra"),
        ("Europe/Podgorica", "Kotor, Budva"), ("Europe/Istanbul", "Cappadocia"),
        ("Asia/Kolkata", "Kerala, Ladakh"), ("Asia/Makassar", "Ubud, Lombok"),
        ("Asia/Bangkok", "Koh Phangan, Koh Tao, Phi Phi"), ("Asia/Manila", "Boracay, Palawan"),
        ("Asia/Tokyo", "Okinawa, Hokkaido, Hakone"), ("Asia/Seoul", "Jeju Island"),
        ("Australia/Sydney", "Byron Bay"), ("Australia/Hobart", "Tasmania"), ("Pacific/Tahiti", "Bora Bora"),
        ("Pacific/Honolulu", "Maui, Oahu, Kauai, Waikiki"), ("Pacific/Galapagos", "Galapagos"),
        ("America/Edmonton", "Banff, Lake Louise"), ("America/Vancouver", "Whistler"),
        ("America/Denver", "Aspen, Vail, Yellowstone"), ("America/Los_Angeles", "Lake Tahoe, Yosemite, Napa Valley"),
        ("America/New_York", "Key West, Martha's Vineyard"), ("America/Lima", "Machu Picchu"),
        ("Pacific/Easter", "Easter Island"), ("Europe/Athens", "Corfu, Rhodes"), ("Europe/Berlin", "Bavaria"),
        ("Europe/London", "Yorkshire, Isle of Wight"), ("America/Halifax", "Nova Scotia"),
        ("America/Winnipeg", "Manitoba"), ("America/Edmonton", "Alberta"),
    ]).merging(districts) { first, _ in first }

    /// Sections of cities that are known by themselves. The ones with a namesake are in `shared`.
    private static let districts = titles([
        ("Europe/London", "Notting Hill, Canary Wharf, Covent Garden, Shoreditch, Mayfair, Camden Town, Brixton"),
        ("America/New_York", "Bronx, The Bronx, Staten Island, Long Island, Times Square, Wall Street, Miami Beach"),
        ("America/Los_Angeles", "Beverly Hills, Santa Monica, Malibu, Venice Beach, Silicon Valley"),
        ("Europe/Paris", "Montmartre, La Defense"), ("Europe/Berlin", "Kreuzberg, Neukolln, Neukoelln"),
        ("Asia/Tokyo", "Shibuya, Shinjuku, Ginza, Harajuku, Akihabara, Roppongi"), ("Asia/Hong_Kong", "Kowloon"),
        ("Asia/Seoul", "Gangnam, Itaewon"), ("America/Sao_Paulo", "Ipanema, Leblon"),
        ("Australia/Sydney", "Bondi, Bondi Beach"),
    ])

    private static func titles(_ rows: [(zone: String, names: String)]) -> [String: (String, String)] {
        var result: [String: (String, String)] = [:]
        for (zone, names) in rows {
            for name in names.components(separatedBy: ", ") { result[key(name)] = (name, zone) }
        }
        return result
    }

    /// States of the US and Australia and Canadian provinces with one time zone, or nearly so. Not Georgia and Washington, which are other places too.
    /// The ones with a namesake are in `shared`.
    private static let states: [String: (String, String)] = titles([
        ("America/Los_Angeles", "Nevada"), ("America/Anchorage", "Alaska"),
        ("America/Denver", "Utah, New Mexico"),
        ("America/Chicago", "Alabama, Arkansas, Illinois, Iowa, Louisiana, Minnesota, Mississippi, "
            + "Missouri, Oklahoma, Texas, Wisconsin"),
        ("America/Vancouver", "British Columbia"), ("America/Regina", "Saskatchewan"),
        ("America/St_Johns", "Newfoundland, Newfoundland and Labrador"),
        ("America/Halifax", "Prince Edward Island"), ("America/Whitehorse", "Yukon"),
        ("America/Edmonton", "Northwest Territories"),
        ("Australia/Brisbane", "Queensland"), ("Australia/Perth", "Western Australia"),
        ("Australia/Sydney", "New South Wales, Australian Capital Territory"),
        ("Australia/Adelaide", "South Australia"), ("Australia/Darwin", "Northern Territory"),
        ("America/New_York", "Connecticut, Delaware, Maine, Maryland, Massachusetts, New Hampshire, "
            + "New Jersey, North Carolina, Ohio, Pennsylvania, Rhode Island, South Carolina, Vermont, "
            + "West Virginia"),
    ])

    /// Well-known places with the same name, the best known first. A small place that shares its name
    /// with a world city is left out, so `paris` is never the one in Texas.
    private static let shared: [String: (String, [(region: String, detail: String, zone: String)])] = {
        let rows = """
            San Jose | US, California, America/Los_Angeles | CR, Costa Rica, America/Costa_Rica
            Cambridge | GB, UK, Europe/London | US, Massachusetts, America/New_York | CA, Ontario, America/Toronto
            Birmingham | GB, UK, Europe/London | US, Alabama, America/Chicago
            Portland | US, Oregon, America/Los_Angeles
            Washington | US, DC, America/New_York
            Manchester | GB, UK, Europe/London
            Athens | GR, Greece, Europe/Athens
            Paris | FR, France, Europe/Paris
            London | GB, UK, Europe/London
            Vancouver | CA, Canada, America/Vancouver
            Melbourne | AU, Australia, Australia/Melbourne
            Dublin | IE, Ireland, Europe/Dublin
            Rome | IT, Italy, Europe/Rome
            Naples | IT, Italy, Europe/Rome
            Hamilton | NZ, New Zealand, Pacific/Auckland | CA, Ontario, America/Toronto | BM, Bermuda, Atlantic/Bermuda
            Newcastle | GB, UK, Europe/London | AU, Australia, Australia/Sydney
            Hyderabad | IN, India, Asia/Kolkata | PK, Pakistan, Asia/Karachi
            Cordoba | AR, Argentina, America/Argentina/Cordoba | ES, Spain, Europe/Madrid | MX, Mexico, America/Mexico_City
            Merida | MX, Mexico, America/Merida | ES, Spain, Europe/Madrid | VE, Venezuela, America/Caracas
            Valencia | ES, Spain, Europe/Madrid | VE, Venezuela, America/Caracas
            Ontario | CA, Canada, America/Toronto
            Barcelona | ES, Spain, Europe/Madrid | VE, Venezuela, America/Caracas
            Victoria | CA, British Columbia, America/Vancouver | AU, Australia, Australia/Melbourne
            Queenstown | NZ, New Zealand, Pacific/Auckland | ZA, South Africa, Africa/Johannesburg
            Cartagena | CO, Colombia, America/Bogota | ES, Spain, Europe/Madrid
            Granada | ES, Spain, Europe/Madrid | NI, Nicaragua, America/Managua
            Toledo | ES, Spain, Europe/Madrid | US, Ohio, America/New_York
            Salamanca | ES, Spain, Europe/Madrid | MX, Mexico, America/Mexico_City
            Pamplona | ES, Spain, Europe/Madrid | CO, Colombia, America/Bogota
            Cadiz | ES, Spain, Europe/Madrid | PH, Philippines, Asia/Manila
            Leon | MX, Mexico, America/Mexico_City | ES, Spain, Europe/Madrid | NI, Nicaragua, America/Managua
            Santa Cruz | BO, Bolivia, America/La_Paz | US, California, America/Los_Angeles
            Santa Fe | US, New Mexico, America/Denver | AR, Argentina, America/Argentina/Cordoba
            San Juan | PR, Puerto Rico, America/Puerto_Rico | AR, Argentina, America/Argentina/San_Juan
            San Luis | AR, Argentina, America/Argentina/San_Luis
            Brest | FR, France, Europe/Paris | BY, Belarus, Europe/Minsk
            Orleans | FR, France, Europe/Paris
            Heidelberg | DE, Germany, Europe/Berlin
            Odessa | UA, Ukraine, Europe/Kiev
            Kochi | IN, India, Asia/Kolkata | JP, Japan, Asia/Tokyo
            Aberdeen | GB, UK, Europe/London
            Dundee | GB, UK, Europe/London
            Norwich | GB, UK, Europe/London
            Plymouth | GB, UK, Europe/London
            Portsmouth | GB, UK, Europe/London | US, Virginia, America/New_York
            York | GB, UK, Europe/London
            Dunedin | NZ, New Zealand, Pacific/Auckland
            Georgetown | GY, Guyana, America/Guyana
            Jackson | US, Mississippi, America/Chicago
            Pasadena | US, California, America/Los_Angeles
            St. Louis | US, Missouri, America/Chicago | SN, Senegal, Africa/Dakar
            St. Paul | US, Minnesota, America/Chicago | RE, Réunion, Indian/Reunion
            St. John's | CA, Newfoundland, America/St_Johns | AG, Antigua, America/Antigua
            Hollywood | US, California, America/Los_Angeles
            Chelsea | GB, London, Europe/London | US, New York, America/New_York
            Soho | GB, London, Europe/London | US, New York, America/New_York
            Greenwich | GB, London, Europe/London | US, Connecticut, America/New_York
            Westminster | GB, London, Europe/London
            Harlem | US, New York, America/New_York
            Palermo | IT, Italy, Europe/Rome | AR, Buenos Aires, America/Argentina/Buenos_Aires
            Copacabana | BR, Rio de Janeiro, America/Sao_Paulo
            Heliopolis | EG, Cairo, Africa/Cairo | DZ, Algeria, Africa/Algiers
            Windsor | GB, England, Europe/London | CA, Ontario, America/Toronto | US, Ontario, America/Toronto
            Durham | GB, England, Europe/London | US, North Carolina, America/New_York
            Camden | GB, London, Europe/London | US, New Jersey, America/New_York | AU, Sydney, Australia/Sydney
            Newport | GB, Wales, Europe/London | US, Rhode Island, America/New_York
            Hampton | US, Virginia, America/New_York | GB, London, Europe/London
            Annandale | US, Virginia, America/New_York | AU, Sydney, Australia/Sydney
            Kingston | JM, Jamaica, America/Jamaica | CA, Ontario, America/Toronto
            Richmond | US, Virginia, America/New_York | GB, London, Europe/London | CA, British Columbia, America/Vancouver
            New Brunswick | CA, Canada, America/Moncton | US, New Jersey, America/New_York
            Cornwall | GB, England, Europe/London | CA, Ontario, America/Toronto
            Essex | GB, England, Europe/London
            Kent | GB, England, Europe/London
            Norfolk | GB, England, Europe/London | US, Virginia, America/New_York
            Suffolk | GB, England, Europe/London | US, Virginia, America/New_York
            Surrey | GB, England, Europe/London | CA, British Columbia, America/Vancouver
            Canterbury | GB, England, Europe/London | NZ, New Zealand, Pacific/Auckland
            Cheltenham | GB, England, Europe/London
            Doncaster | GB, England, Europe/London
            Guildford | GB, England, Europe/London
            Rugby | GB, England, Europe/London
            Santo Domingo | DO, Dominican Republic, America/Santo_Domingo
            Bari | IT, Italy, Europe/Rome
            Munster | DE, Germany, Europe/Berlin | IE, Ireland, Europe/Dublin
            Savannah | US, Georgia, America/New_York
            Bridgeport | US, Connecticut, America/New_York
            Brownsville | US, Texas, America/Chicago
            Wilmington | US, North Carolina, America/New_York
            Whitehorse | CA, Yukon, America/Whitehorse
            Chihuahua | MX, Mexico, America/Chihuahua
            Trujillo | PE, Peru, America/Lima | VE, Venezuela, America/Caracas
            La Rioja | AR, Argentina, America/Argentina/La_Rioja | ES, Spain, Europe/Madrid
            Santarem | BR, Brazil, America/Santarem | PT, Portugal, Europe/Lisbon
            Bali | ID, Indonesia, Asia/Makassar
            Goa | IN, India, Asia/Kolkata
            Tuscany | IT, Italy, Europe/Rome
            Arizona | US, US state, America/Phoenix
            Colorado | US, US state, America/Denver
            Montana | US, US state, America/Denver | BG, Bulgaria, Europe/Sofia
            Virginia | US, US state, America/New_York
            Wyoming | US, US state, America/Denver
            """
        var result: [String: (String, [(region: String, detail: String, zone: String)])] = [:]
        for row in rows.split(separator: "\n") {
            let fields = row.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            result[key(fields[0])] = (fields[0], fields.dropFirst().map {
                let parts = $0.components(separatedBy: ", ")
                return (parts[0], parts[1], parts[2])
            })
        }
        return result
    }()

    /// Countries and states with more than one time zone, and names of both a country and a state.
    private static let severalZones: Set<String> = [
        "usa", "us", "united states", "united states of america", "america", "canada", "australia",
        "russia", "brazil", "mexico", "indonesia", "kazakhstan", "mongolia", "chile", "ecuador",
        "kiribati", "micronesia", "papua new guinea", "greenland", "georgia", "congo",
        "democratic republic of the congo", "dr congo",
        "florida", "idaho", "indiana", "kansas", "kentucky", "michigan", "nebraska", "north dakota", "oregon",
        "south dakota", "tennessee", "nunavut",
    ]
}
