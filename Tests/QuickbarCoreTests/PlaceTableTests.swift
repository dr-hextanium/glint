import Foundation
import Testing
@testable import QuickbarCore

/// Well-known places and the time zone each should have, written down before looking at what the index says.
/// The hundred most populous cities, then districts, regions and islands, many with a namesake elsewhere.
struct PlaceTableTests {
    /// `name | zone`, or `name | zone in the US | zone in the UK`. `-` is no answer.
    static let table = """
        tokyo | Asia/Tokyo
        delhi | Asia/Kolkata
        shanghai | Asia/Shanghai
        dhaka | Asia/Dhaka
        sao paulo | America/Sao_Paulo
        cairo | Africa/Cairo
        mexico city | America/Mexico_City
        beijing | Asia/Shanghai
        mumbai | Asia/Kolkata
        osaka | Asia/Tokyo
        chongqing | Asia/Shanghai
        karachi | Asia/Karachi
        kinshasa | Africa/Kinshasa
        lagos | Africa/Lagos
        istanbul | Europe/Istanbul
        kolkata | Asia/Kolkata
        buenos aires | America/Argentina/Buenos_Aires
        manila | Asia/Manila
        guangzhou | Asia/Shanghai
        tianjin | Asia/Shanghai
        lahore | Asia/Karachi
        bangalore | Asia/Kolkata
        rio de janeiro | America/Sao_Paulo
        shenzhen | Asia/Shanghai
        moscow | Europe/Moscow
        chennai | Asia/Kolkata
        bogota | America/Bogota
        jakarta | Asia/Jakarta
        lima | America/Lima
        paris | Europe/Paris
        bangkok | Asia/Bangkok
        hyderabad | Asia/Kolkata
        seoul | Asia/Seoul
        nanjing | Asia/Shanghai
        chengdu | Asia/Shanghai
        london | Europe/London
        luanda | Africa/Luanda
        tehran | Asia/Tehran
        ho chi minh city | Asia/Ho_Chi_Minh
        nagoya | Asia/Tokyo
        xi'an | Asia/Shanghai
        ahmedabad | Asia/Kolkata
        wuhan | Asia/Shanghai
        kuala lumpur | Asia/Kuala_Lumpur
        hangzhou | Asia/Shanghai
        suzhou | Asia/Shanghai
        surat | Asia/Kolkata
        dar es salaam | Africa/Dar_es_Salaam
        new york | America/New_York
        baghdad | Asia/Baghdad
        shenyang | Asia/Shanghai
        riyadh | Asia/Riyadh
        hong kong | Asia/Hong_Kong
        foshan | Asia/Shanghai
        dongguan | Asia/Shanghai
        pune | Asia/Kolkata
        santiago | America/Santiago
        harbin | Asia/Shanghai
        madrid | Europe/Madrid
        khartoum | Africa/Khartoum
        toronto | America/Toronto
        johannesburg | Africa/Johannesburg
        belo horizonte | America/Sao_Paulo
        dalian | Asia/Shanghai
        singapore | Asia/Singapore
        qingdao | Asia/Shanghai
        zhengzhou | Asia/Shanghai
        jinan | Asia/Shanghai
        abidjan | Africa/Abidjan
        barcelona | Europe/Madrid
        yangon | Asia/Yangon
        addis ababa | Africa/Addis_Ababa
        alexandria | Africa/Cairo
        saint petersburg | Europe/Moscow
        nairobi | Africa/Nairobi
        chittagong | Asia/Dhaka
        guadalajara | America/Mexico_City
        fukuoka | Asia/Tokyo
        ankara | Europe/Istanbul
        hanoi | Asia/Ho_Chi_Minh
        melbourne | Australia/Melbourne
        monterrey | America/Monterrey
        sydney | Australia/Sydney
        cape town | Africa/Johannesburg
        brasilia | America/Sao_Paulo
        kano | Africa/Lagos
        accra | Africa/Accra
        kabul | Asia/Kabul
        jeddah | Asia/Riyadh
        changsha | Asia/Shanghai
        kunming | Asia/Shanghai
        casablanca | Africa/Casablanca
        amman | Asia/Amman
        algiers | Africa/Algiers
        busan | Asia/Seoul
        berlin | Europe/Berlin
        los angeles | America/Los_Angeles
        chicago | America/Chicago
        kyiv | Europe/Kiev
        taipei | Asia/Taipei
        santo domingo | America/Santo_Domingo
        caracas | America/Caracas
        aarhus | Europe/Copenhagen
        zuerich | Europe/Zurich
        malmoe | Europe/Stockholm
        whitehorse | America/Whitehorse
        savannah | America/New_York
        bari | Europe/Rome
        trujillo | America/Lima
        chihuahua | America/Chihuahua
        munster | Europe/Berlin
        windsor | America/Toronto | Europe/London
        richmond | America/New_York | Europe/London
        springfield | -
        hollywood | America/Los_Angeles
        beverly hills | America/Los_Angeles
        brooklyn | America/New_York
        manhattan | America/New_York
        bronx | America/New_York
        harlem | America/New_York
        soho | America/New_York | Europe/London
        chelsea | America/New_York | Europe/London
        greenwich | America/New_York | Europe/London
        westminster | Europe/London
        camden | America/New_York | Europe/London
        durham | America/New_York | Europe/London
        newport | America/New_York | Europe/London
        notting hill | Europe/London
        canary wharf | Europe/London
        palermo | Europe/Rome
        copacabana | America/Sao_Paulo
        ipanema | America/Sao_Paulo
        heliopolis | Africa/Cairo
        montmartre | Europe/Paris
        kreuzberg | Europe/Berlin
        shibuya | Asia/Tokyo
        shinjuku | Asia/Tokyo
        kowloon | Asia/Hong_Kong
        gangnam | Asia/Seoul
        bondi beach | Australia/Sydney
        new brunswick | America/New_York | America/Moncton
        cornwall | Europe/London
        essex | Europe/London
        norfolk | America/New_York | Europe/London
        suffolk | America/New_York | Europe/London
        surrey | Europe/London
        kent | Europe/London
        yorkshire | Europe/London
        bavaria | Europe/Berlin
        quebec | America/Toronto
        nova scotia | America/Halifax
        montana | America/Denver
        wyoming | America/Denver
        virginia | America/New_York
        georgia | -
        bali | Asia/Makassar
        zanzibar | Africa/Dar_es_Salaam
        phuket | Asia/Bangkok
        ibiza | Europe/Madrid
        corfu | Europe/Athens
        easter island | Pacific/Easter
        guam | Pacific/Guam
        borneo | -
        """.split(separator: "\n").map { line in
            line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        }

    @Test func hasEnoughPlaces() {
        #expect(Set(Self.table.map(\.first)).count == Self.table.count)
        #expect(Self.table.count >= 150)
    }

    @Test(arguments: table, ["en_US", "en_GB"])
    func place(row: [String], locale: String) throws {
        let region = try #require(Locale(identifier: locale).region?.identifier)
        let expected = row[region == "GB" && row.count == 3 ? 2 : 1]
        for day in ["2026-01-15T12:00:00Z", "2026-07-15T12:00:00Z"] {
            let date = try Date(day, strategy: .iso8601)
            let place = Place.named(row[0], at: date, region: region)
            guard expected != "-" else {
                #expect(place == nil, "\(row[0])")
                continue
            }
            let zone = try #require(TimeZone(identifier: expected), "\(expected)")
            #expect(place?.zone.secondsFromGMT(for: date) == zone.secondsFromGMT(for: date), "\(row[0]) \(day)")
        }
    }
}
