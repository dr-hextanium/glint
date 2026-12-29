import Foundation

/// Exponents of the base quantities. Two quantities convert into each other only when these match.
struct Dimensions: Equatable, Sendable {
    private var exponents = SIMD16<Int>(repeating: 0)

    static let none = Dimensions()
    static let baseSymbols = ["m", "kg", "s", "A", "K", "mol", "lm", "B", "money", "deg"]
    static let angle = Dimensions(text: "deg")

    init() {}

    /// `kg m s-2`
    init(text: some StringProtocol) {
        for part in text.split(separator: " ") {
            let symbol = part.prefix { $0.isLetter }
            guard let index = Self.baseSymbols.firstIndex(of: String(symbol)) else {
                preconditionFailure("unknown base unit \(part)")
            }
            exponents[index] += Int(part.dropFirst(symbol.count)) ?? 1
        }
    }

    func adding(_ other: Dimensions, times count: Int) -> Dimensions {
        var sum = self
        sum.exponents = exponents &+ other.exponents &* count
        return sum
    }

    /// Nil when an exponent is odd.
    var halved: Dimensions? {
        var half = self
        for index in 0..<Self.baseSymbols.count {
            guard exponents[index].isMultiple(of: 2) else { return nil }
            half.exponents[index] = exponents[index] / 2
        }
        return half
    }
}

struct Unit: Sendable {
    /// Shown after numbers, and unique.
    let symbol: String
    let factor: Number
    let dimensions: Dimensions
    /// Added before `factor` applies. Only Celsius and Fahrenheit have one.
    var offset: ExactNumber?
    /// Shown with the answer when the unit could be meant in more than one way.
    var note: String?

    var isMoney: Bool { dimensions == Dimensions(text: "money") }
}

/// Every unit the calculator knows, defined here because tables elsewhere often round to six digits
/// (psi, horsepower, mmHg, troy ounce).
/// Factors are exact by definition unless they come from a measured constant.
struct UnitTable: Sendable {
    static let shared = UnitTable()

    /// Case matters: `mW` and `MW`, `Mb` and `MB`.
    private(set) var symbols: [String: Unit] = [:]
    /// Written out names, in lowercase.
    private(set) var names: [String: Unit] = [:]
    /// Symbols in the wrong case, only where one unit is possible.
    private var relaxed: [String: Unit] = [:]
    /// Symbols that SI prefixes go with, in lowercase.
    private var metric: Set<String> = ["b", "bit", "bar", "cal"]
    /// Spellings that were defined twice. Always empty, a test checks it.
    private(set) var duplicates: [String] = []

    /// Too likely to mean something else.
    private static let refused: Set<String> = ["a", "b", "k", "G", "M", "mt", "MT", "u", "Mt", "Pb"]

    func unit(_ text: String) -> Unit? {
        guard !Self.refused.contains(text) else { return nil }
        if let unit = symbols[text] ?? names[text.lowercased()] { return unit }
        // `mPa` is millipascal although nobody listed it, never megapascal.
        guard let letter = text.first, let (_, exponent) = Self.prefixes[letter == "u" ? "µ" : letter],
              metric.contains(text.dropFirst().lowercased()) else { return relaxed[text.lowercased()] }
        if let unit = symbols[String(text.dropFirst())], Self.scalable(unit) {
            return Unit(
                symbol: "\(letter == "u" ? "µ" : letter)" + unit.symbol,
                factor: unit.factor.times(Self.factor("1e\(exponent)")), dimensions: unit.dimensions)
        }
        // `ma` can only be mA. All lowercase `mhz` is common, and never millihertz.
        guard let unit = relaxed[text.lowercased()], unit.symbol.first == letter || text == "mhz"
        else { return nil }
        return unit
    }

    /// Bits and bytes have no small prefixes, and their large ones are in the table.
    private static func scalable(_ unit: Unit) -> Bool { unit.dimensions != Dimensions(text: "B") }

    private init() {
        for line in Self.definitions.split(separator: "\n") {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            precondition(fields.count >= 4, "bad unit: \(line)")
            let list = { (text: String) in
                text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            }
            let unitSymbols = list(fields[0]), unitNames = list(fields[1])
            let factor = Self.factor(fields[2])
            let dimensions = Dimensions(text: fields[3])
            var unit = Unit(symbol: unitSymbols[0], factor: factor, dimensions: dimensions)
            switch unit.symbol {
            case "°C": unit.offset = ExactNumber(text: "273.15")
            case "°F": unit.offset = ExactNumber(text: "459.67")
            case "yr": unit.note = "average year of 365.2425 days"
            case "month": unit.note = "average month of 30.436875 days"
            default: break
            }
            add(unit, unitSymbols, unitNames)
            guard fields.count > 4 else { continue }
            metric.formUnion(unitSymbols.map { $0.lowercased() })
            for letter in fields[4] {
                guard let (name, exponent) = Self.prefixes[letter] else {
                    preconditionFailure("unknown prefix \(letter)")
                }
                let scaled = Unit(
                    symbol: "\(letter)" + unit.symbol,
                    factor: factor.times(Self.factor("1e\(exponent)")), dimensions: dimensions)
                let spellings = letter == "µ" ? ["µ", "u"] : ["\(letter)"]
                add(scaled, spellings.flatMap { start in unitSymbols.map { start + $0 } },
                    unitNames.map { name + $0 })
            }
        }
        symbols["mcg"] = symbols["µg"]
        // On its own the word means what is printed on food.
        if var unit = symbols["kcal"] {
            unit.note = "food calories"
            for name in ["calorie", "calories"] { names[name] = unit }
        }
        var candidates: [String: [Unit]] = [:]
        for (text, unit) in symbols { candidates[text.lowercased(), default: []].append(unit) }
        relaxed = candidates.compactMapValues { units in
            Set(units.map(\.symbol)).count == 1 ? units[0] : nil
        }
    }

    private mutating func add(_ unit: Unit, _ unitSymbols: [String], _ unitNames: [String]) {
        for text in unitSymbols where symbols.updateValue(unit, forKey: text) != nil {
            duplicates.append(text)
        }
        for text in unitNames where names.updateValue(unit, forKey: text) != nil {
            duplicates.append(text)
        }
    }

    /// `0.45359237*9.80665/0.00064516`, left to right.
    private static func factor(_ text: String) -> Number {
        var result = Number(1)
        var isDividing = false
        var rest = Substring(text)
        while !rest.isEmpty {
            let literal = rest.prefix { $0 != "*" && $0 != "/" }
            guard let number = literal == "pi" ? .pi : Number(literal: literal) else {
                preconditionFailure("bad factor \(text)")
            }
            result = isDividing ? result.divided(by: number) ?? result : result.times(number)
            rest = rest.dropFirst(literal.count)
            isDividing = rest.first == "/"
            rest = rest.dropFirst()
        }
        return result
    }

    private static let prefixes: [Character: (String, Int)] = [
        "f": ("femto", -15), "p": ("pico", -12), "n": ("nano", -9), "µ": ("micro", -6),
        "m": ("milli", -3), "c": ("centi", -2), "d": ("deci", -1), "h": ("hecto", 2),
        "k": ("kilo", 3), "M": ("mega", 6), "G": ("giga", 9), "T": ("tera", 12), "P": ("peta", 15),
    ]

    /// Symbols, the first is shown | names | factor to SI, bytes or degrees | base units | prefixes
    private static let definitions = """
        m | meter, meters, metre, metres | 1 | m | fpnµmcdk
        in | inch, inches | 0.0254 | m
        ft | foot, feet | 0.3048 | m
        yd, yds | yard, yards | 0.9144 | m
        mi | mile, miles | 1609.344 | m
        mil | mil, mils, thou | 0.0000254 | m
        nmi | nautical mile, nautical miles | 1852 | m
        Å | angstrom, angstroms, ångström, ångströms | 1e-10 | m
        µ | micron, microns | 1e-6 | m
        AU, au | astronomical unit, astronomical units | 149597870700 | m
        ly | light year, light years, lightyear, lightyears, light-year, light-years | 9460730472580800 | m
        pc | parsec, parsecs | 149597870700*648000/pi | m
        fathom | fathom, fathoms | 1.8288 | m
        furlong | furlong, furlongs | 201.168 | m
        acre, ac | acre, acres | 4046.8564224 | m2
        ha | hectare, hectares | 10000 | m2
        sq ft, sqft | | 0.09290304 | m2
        sq in, sqin | | 0.00064516 | m2
        sq mi, sqmi | | 2589988.110336 | m2
        sq m, sqm | | 1 | m2
        L, l | liter, liters, litre, litres | 0.001 | m3 | nµmcd
        cc | | 0.000001 | m3
        US gal, gal | gallon, gallons, us gallon, us gallons | 0.003785411784 | m3
        US qt, qt | quart, quarts, us quart, us quarts | 0.000946352946 | m3
        US pt, pt | pint, pints, us pint, us pints | 0.000473176473 | m3
        US cup, cup | cup, cups, us cup, us cups | 0.0002365882365 | m3
        US fl oz, fl oz, floz | fluid ounce, fluid ounces, us fluid ounce, us fluid ounces | 0.0000295735295625 | m3
        US tbsp, tbsp | tablespoon, tablespoons | 0.00001478676478125 | m3
        US tsp, tsp | teaspoon, teaspoons | 0.00000492892159375 | m3
        imp gal | imperial gallon, imperial gallons, uk gallon, uk gallons | 0.00454609 | m3
        imp qt | imperial quart, imperial quarts, uk quart, uk quarts | 0.0011365225 | m3
        imp pt | imperial pint, imperial pints, uk pint, uk pints | 0.00056826125 | m3
        imp fl oz | imperial fluid ounce, imperial fluid ounces, uk fluid ounce, uk fluid ounces | 0.0000284130625 | m3
        bbl | oil barrel, oil barrels | 0.158987294928 | m3
        g | gram, grams, gramme, grammes | 0.001 | kg | pnµmck
        lb, lbs | pound, pounds | 0.45359237 | kg
        oz | ounce, ounces | 0.028349523125 | kg
        st | stone, stones | 6.35029318 | kg
        t | tonne, tonnes, metric ton, metric tons | 1000 | kg
        short ton | ton, tons, short ton, short tons, us ton, us tons | 907.18474 | kg
        ct | carat, carats | 0.0002 | kg
        oz t | troy ounce, troy ounces, ounce troy, ounces troy | 0.0311034768 | kg
        slug | slug, slugs | 0.45359237*9.80665/0.3048 | kg
        Da | dalton, daltons, amu, atomic mass unit, atomic mass units | 1.66053906892e-27 | kg | k
        s, sec, secs | second, seconds | 1 | s | fpnµm
        min, mins | minute, minutes | 60 | s
        h, hr, hrs | hour, hours | 3600 | s
        day, d | day, days | 86400 | s
        week, wk | week, weeks | 604800 | s
        fortnight | fortnight, fortnights | 1209600 | s
        month | month, months | 2629746 | s
        yr | year, years | 31556952 | s
        mph | miles per hour | 0.44704 | m s-1
        km/h, kph, kmh | kilometers per hour, kilometres per hour | 1/3.6 | m s-1
        kn, kt, kts | knot, knots | 1852/3600 | m s-1
        A | ampere, amperes, amp, amps | 1 | A | nµmk
        V | volt, volts | 1 | m2 kg s-3 A-1 | nµmk
        W | watt, watts | 1 | m2 kg s-3 | nµmkMGT
        hp | horsepower, mechanical horsepower | 0.45359237*9.80665*0.3048*550 | m2 kg s-3
        Ω | ohm, ohms | 1 | m2 kg s-3 A-2 | mkM
        S | siemens | 1 | m-2 kg-1 s3 A2 | nµm
        farad | farad, farads | 1 | m-2 kg-1 s4 A2
        µF, uF | microfarad, microfarads | 1e-6 | m-2 kg-1 s4 A2
        nF | nanofarad, nanofarads | 1e-9 | m-2 kg-1 s4 A2
        pF | picofarad, picofarads | 1e-12 | m-2 kg-1 s4 A2
        H | henry, henries, henrys | 1 | m2 kg s-2 A-2 | nµm
        coulomb | coulomb, coulombs | 1 | s A
        Ah | ampere hour, ampere hours, amp hour, amp hours | 3600 | s A | µmk
        T | tesla, teslas | 1 | kg s-2 A-1 | nµm
        gauss | gauss | 0.0001 | kg s-2 A-1
        Wb | weber, webers | 1 | m2 kg s-2 A-1 | m
        N | newton, newtons | 1 | m kg s-2 | nµmkM
        N·m, Nm | newton meter, newton meters, newton metre, newton metres, newton-meter, newton-meters | 1 | m2 kg s-2 | mkM
        lbf | pound force, pounds force, pounds of force, pound-force | 0.45359237*9.80665 | m kg s-2
        kgf | kilogram force, kilograms force, kilogram-force | 9.80665 | m kg s-2
        dyn | dyne, dynes | 0.00001 | m kg s-2
        J | joule, joules | 1 | m2 kg s-2 | nµmkMG
        cal | small calorie, small calories | 4.184 | m2 kg s-2
        kcal, Cal | kilocalorie, kilocalories, food calorie, food calories | 4184 | m2 kg s-2
        Wh | watt hour, watt hours, watt-hour, watt-hours | 3600 | m2 kg s-2 | mkMGT
        eV | electronvolt, electronvolts, electron volt, electron volts | 1.602176634e-19 | m2 kg s-2 | mkMGT
        erg | erg, ergs | 1e-7 | m2 kg s-2
        BTU, Btu | british thermal unit, british thermal units | 1055.05585262 | m2 kg s-2
        Pa | pascal, pascals | 1 | m-1 kg s-2 | hkMG
        bar | bar, bars | 100000 | m-1 kg s-2
        mbar | millibar, millibars | 100 | m-1 kg s-2
        atm | atmosphere, atmospheres | 101325 | m-1 kg s-2
        torr | torr | 101325/760 | m-1 kg s-2
        mmHg | millimeters of mercury, millimetres of mercury | 133.322387415 | m-1 kg s-2
        inHg | inches of mercury | 3386.388640341 | m-1 kg s-2
        psi | pounds per square inch | 0.45359237*9.80665/0.00064516 | m-1 kg s-2
        ksi | | 1000*0.45359237*9.80665/0.00064516 | m-1 kg s-2
        Hz | hertz | 1 | s-1 | kMGT
        rpm | revolutions per minute | 1/60 | s-1
        bpm | beats per minute | 1/60 | s-1
        Bq | becquerel, becquerels | 1 | s-1 | kMG
        Ci | curie, curies | 37000000000 | s-1 | µm
        mol | mole, moles | 1 | mol | nµmk
        mol/L | molar | 1000 | mol m-3
        mM | millimolar | 1 | mol m-3
        µM, uM | micromolar | 0.001 | mol m-3
        nM | nanomolar | 0.000001 | mol m-3
        lm | lumen, lumens | 1 | lm
        lx | lux | 1 | lm m-2
        °, deg | degree, degrees | 1 | deg
        rad | radian, radians | 180/pi | deg | m
        grad | gradian, gradians | 0.9 | deg
        arcmin | arcminute, arcminutes, arc minute, arc minutes | 1/60 | deg
        arcsec | arcsecond, arcseconds, arc second, arc seconds | 1/3600 | deg
        rev | revolution, revolutions | 360 | deg
        K | kelvin, kelvins | 1 | K | m
        °C, C, degC | celsius, degree celsius, degrees celsius, centigrade, degrees c, deg c | 1 | K
        °F, F, degF | fahrenheit, degree fahrenheit, degrees fahrenheit, degrees f, deg f | 5/9 | K
        B | byte, bytes | 1 | B
        kB, KB, kb | kilobyte, kilobytes | 1000 | B
        MB, mb | megabyte, megabytes | 1000000 | B
        GB, gb | gigabyte, gigabytes | 1000000000 | B
        TB, tb | terabyte, terabytes | 1000000000000 | B
        PB, pb | petabyte, petabytes | 1000000000000000 | B
        KiB | kibibyte, kibibytes | 1024 | B
        MiB | mebibyte, mebibytes | 1048576 | B
        GiB | gibibyte, gibibytes | 1073741824 | B
        TiB | tebibyte, tebibytes | 1099511627776 | B
        bit, bits | bit, bits | 0.125 | B
        kbit, Kb | kilobit, kilobits | 125 | B
        Mbit, Mb | megabit, megabits | 125000 | B
        Gbit, Gb | gigabit, gigabits | 125000000 | B
        Tbit, Tb | terabit, terabits | 125000000000 | B
        bps | bits per second | 0.125 | B s-1
        kbps, Kbps | kilobits per second | 125 | B s-1
        Mbps, mbps | megabits per second | 125000 | B s-1
        Gbps, gbps | gigabits per second | 125000000 | B s-1
        KBps | kilobytes per second | 1000 | B s-1
        MBps | megabytes per second | 1000000 | B s-1
        GBps | gigabytes per second | 1000000000 | B s-1
        mpg | miles per gallon | 1609.344/0.003785411784 | m-2
        L/100km, l/100km | liters per 100 km, liters per 100 kilometers, litres per 100 km, litres per 100 kilometres | 0.00000001 | m2
        """
}

extension Number {
    static let pi = Number(value: .pi, error: Double.pi.ulp)
    static let e = Number(value: M_E, error: M_E.ulp)
}

/// Physical constants. Exact by definition, or CODATA 2022.
enum Constants {
    static let byName: [String: (Quantity, String)] = {
        let rows: [(names: [String], value: String, units: [(String, Int)])] = [
            (["speed of light"], "299792458", [("m", 1), ("s", -1)]),
            (["planck constant", "planck's constant"], "6.62607015e-34", [("J", 1), ("s", 1)]),
            (["boltzmann constant", "boltzmann's constant"], "1.380649e-23", [("J", 1), ("K", -1)]),
            (["avogadro constant", "avogadro number", "avogadro's number"], "6.02214076e23", [("mol", -1)]),
            (["elementary charge", "electron charge"], "1.602176634e-19", [("coulomb", 1)]),
            (["gas constant"], "8.31446261815324", [("J", 1), ("mol", -1), ("K", -1)]),
            (["gravitational constant"], "6.67430e-11", [("m", 3), ("kg", -1), ("s", -2)]),
            (["electron mass", "mass of electron"], "9.1093837139e-31", [("kg", 1)]),
            (["proton mass", "mass of proton"], "1.67262192595e-27", [("kg", 1)]),
            (["standard gravity"], "9.80665", [("m", 1), ("s", -2)]),
            (["vacuum permittivity"], "8.8541878188e-12", [("farad", 1), ("m", -1)]),
        ]
        var result: [String: (Quantity, String)] = [
            "pi": (Quantity(number: .pi), "π"), "π": (Quantity(number: .pi), "π"),
            "e": (Quantity(number: .e), "e"),
            "tau": (Quantity(number: Number(2).times(.pi)), "τ"),
        ]
        for row in rows {
            guard let number = Number(literal: row.value) else { continue }
            let units = row.units.compactMap { name, exponent in
                UnitTable.shared.unit(name).map { UnitPower(unit: $0, exponent: exponent) }
            }
            for name in row.names { result[name] = (Quantity(number: number, units: units), row.names[0]) }
        }
        return result
    }()
}
