import Foundation

struct UnitPower: Sendable {
    let unit: Unit
    var exponent: Int
}

/// A number with units, `9.8 m/s²`. No units means a plain number.
struct Quantity: Sendable {
    var number: Number
    var units: [UnitPower]

    init(number: Number, units: [UnitPower] = []) {
        self.number = number
        self.units = units
    }

    var dimensions: Dimensions {
        units.reduce(.none) { $0.adding($1.unit.dimensions, times: $1.exponent) }
    }

    /// 20 °C is a point on a scale. Adding or multiplying such values is not defined here.
    var isPointOnScale: Bool { units.contains { $0.unit.offset != nil } }

    /// The number in base units. Nil for compounds of a scale, such as J/°C.
    var baseNumber: Number? {
        if isPointOnScale {
            guard units.count == 1, units[0].exponent == 1, let offset = units[0].unit.offset
            else { return nil }
            return number.plus(Number(offset)).times(units[0].unit.factor)
        }
        return Self.scale(units).map(number.times)
    }

    private static func scale(_ units: [UnitPower]) -> Number? {
        units.reduce(Number(1)) { product, part in
            guard let factor = part.unit.factor.power(Number(Int128(part.exponent))) else { return nil }
            return product?.times(factor)
        }
    }

    /// Nil when the units do not measure the same thing.
    func converted(to target: [UnitPower]) -> Quantity? {
        guard let base = baseNumber else { return nil }
        let wanted = Quantity(number: Number(0), units: target)
        guard dimensions == wanted.dimensions, dimensions != .none || target.isEmpty else {
            return consumption(to: wanted, base)
        }
        if wanted.isPointOnScale {
            guard target.count == 1, target[0].exponent == 1, let offset = target[0].unit.offset,
                  isPointOnScale || units.count == 1, base.value >= 0,
                  let value = base.divided(by: target[0].unit.factor)
            else { return nil }
            return Quantity(number: value.minus(Number(offset)), units: target)
        }
        // Nothing is colder than absolute zero.
        guard !isPointOnScale || base.value >= 0,
              let scale = Self.scale(target), let value = base.divided(by: scale)
        else { return nil }
        return Quantity(number: value, units: target)
    }

    /// Miles per gallon and liters per 100 km are each other's inverse.
    private func consumption(to target: Quantity, _ base: Number) -> Quantity? {
        let fuel = ["mpg", "L/100km"]
        guard units.count == 1, target.units.count == 1, units[0].exponent == 1,
              target.units[0].exponent == 1, fuel.contains(units[0].unit.symbol),
              fuel.contains(target.units[0].unit.symbol),
              let value = Number(1).divided(by: base)?.divided(by: target.units[0].unit.factor)
        else { return nil }
        return Quantity(number: value, units: target.units)
    }

    func times(_ other: Quantity) -> Quantity? { combined(other, sign: 1) }
    func divided(by other: Quantity) -> Quantity? { combined(other, sign: -1) }

    private func combined(_ other: Quantity, sign: Int) -> Quantity? {
        guard !isPointOnScale, !other.isPointOnScale,
              let value = sign > 0 ? number.times(other.number) : number.divided(by: other.number)
        else { return nil }
        var result = Quantity(number: value, units: units)
        for part in other.units {
            let exponent = part.exponent * sign
            // `5 m * 3 ft`: one unit for each kind of quantity.
            guard let index = result.units.firstIndex(where: {
                $0.unit.dimensions == part.unit.dimensions
            }) else {
                result.units.append(UnitPower(unit: part.unit, exponent: exponent))
                continue
            }
            let mine = result.units[index].unit
            if mine.symbol != part.unit.symbol {
                guard let ratio = part.unit.factor.divided(by: mine.factor)?
                    .power(Number(Int128(exponent))) else { return nil }
                result.number = result.number.times(ratio)
            }
            result.units[index].exponent += exponent
            if result.units[index].exponent == 0 { result.units.remove(at: index) }
        }
        return result
    }

    func power(_ exponent: Quantity) -> Quantity? {
        guard exponent.units.isEmpty, let value = number.power(exponent.number) else { return nil }
        guard !units.isEmpty else { return Quantity(number: value) }
        guard !isPointOnScale, let whole = exponent.number.exact, whole.isInteger,
              (-9...9).contains(whole.numerator), whole != .zero else { return nil }
        return Quantity(number: value, units: units.map {
            UnitPower(unit: $0.unit, exponent: $0.exponent * Int(whole.numerator))
        })
    }

    /// `50 kg m/s²` as 490 N, `60 mph * 2 h` as miles.
    func simplified() -> Quantity? {
        guard units.count > 1 else { return self }
        let mine = dimensions
        if mine == .none { return converted(to: []) }
        let symbols = Set(units.map(\.unit.symbol))
        let lengths = symbols.contains("mph") ? ["mi"] : symbols.contains("km/h") ? ["km"] : []
        for name in lengths + Self.named {
            guard let unit = UnitTable.shared.unit(name), unit.dimensions == mine else { continue }
            return converted(to: [UnitPower(unit: unit, exponent: 1)])
        }
        return self
    }

    private static let named = [
        "N", "J", "W", "Pa", "V", "ohm", "A", "coulomb", "T", "Wb", "H", "m", "s", "kg", "mol", "B",
    ]

    /// `kg·m/s²`
    static func symbol(_ units: [UnitPower]) -> String {
        func text(_ part: UnitPower) -> String {
            let superscripts = Array("⁰¹²³⁴⁵⁶⁷⁸⁹")
            let size = abs(part.exponent)
            return part.unit.symbol + (size == 1 ? "" : String("\(size)".compactMap {
                $0.wholeNumberValue.map { superscripts[$0] }
            }))
        }
        let top = units.filter { $0.exponent > 0 }.map(text).joined(separator: "·")
        let bottom = units.filter { $0.exponent < 0 }.map(text)
        guard !bottom.isEmpty else { return top }
        return top + "/" + (bottom.count == 1 ? bottom[0] : "(" + bottom.joined(separator: "·") + ")")
    }

    /// The unit as it follows `number`, with its space.
    static func suffix(_ units: [UnitPower], after number: String) -> String {
        let symbol = Self.symbol(units)
        if symbol.isEmpty || symbol == "°" { return symbol }
        let isCounted = ["day", "week", "month", "fortnight"].contains(symbol)
        return " " + symbol + (isCounted && number != "1" ? "s" : "")
    }
}
