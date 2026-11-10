import Foundation

// MARK: - Пересчёт мер и денег (ADR-120)

/// Числа и единицы в карточке реалии. Пишутся по-русски (запятая, неразрывный
/// пробел между разрядами), как и сами пояснения словаря: это часть комментария,
/// а не интерфейс.
public enum RealiaConversion {
    /// Неразрывный пробел: «5 км», «2 000 ₽» не рвутся по строке.
    static let space = "\u{00A0}"

    /// Число по-русски: не больше `fraction` знаков после запятой, без хвостовых нулей.
    public static func number(_ value: Double, fraction: Int) -> String {
        let scale = pow(10, Double(fraction))
        let rounded = (value * scale).rounded() / scale
        var integer = Int(rounded.rounded(.towardZero))
        var remainder = Int(((abs(rounded) - Double(abs(integer))) * scale).rounded())
        if remainder >= Int(scale) {
            integer += rounded < 0 ? -1 : 1
            remainder = 0
        }
        var digits = String(abs(integer))
        if digits.count > 3 {
            var grouped = ""
            for (offset, character) in digits.reversed().enumerated() {
                if offset > 0, offset % 3 == 0 { grouped.append(contentsOf: space.reversed()) }
                grouped.append(character)
            }
            digits = String(grouped.reversed())
        }
        var text = (rounded < 0 && (integer != 0 || remainder != 0) ? "−" : "") + digits
        if fraction > 0, remainder > 0 {
            var tail = String(remainder)
            tail = String(repeating: "0", count: max(fraction - tail.count, 0)) + tail
            while tail.hasSuffix("0") { tail.removeLast() }
            text += "," + tail
        }
        return text
    }

    /// Значение меры в удобной единице: (число, единица).
    static func scaled(_ value: Double, kind: RealiaMeasure.Kind) -> (Double, String) {
        switch kind {
        case .length:
            if value >= 1000 { return (value / 1000, "км") }
            if value >= 0.1 { return (value, "м") }
            return (value * 100, "см")
        case .weight:
            if value >= 1000 { return (value / 1000, "т") }
            if value >= 1 { return (value, "кг") }
            return (value * 1000, "г")
        case .volume:
            if value >= 1 { return (value, "л") }
            return (value * 1000, "мл")
        case .area:
            if value >= 1_000_000 { return (value / 1_000_000, "км²") }
            if value >= 10_000 { return (value / 10_000, "га") }
            return (value, "м²")
        }
    }

    /// Одна единица — точно, как в справочнике: «1,0668 км», «0,7112 м», «16,3805 кг».
    public static func exact(_ measure: RealiaMeasure) -> String {
        let (value, unit) = scaled(measure.value, kind: measure.kind)
        return (measure.isApproximate ? "≈" + space : "") + number(value, fraction: 4) + space + unit
    }

    /// Несколько единиц — округлённо, до трёх значащих цифр: «5,33 км».
    public static func approximate(_ measure: RealiaMeasure, quantity: Double) -> String {
        let (value, unit) = scaled(measure.value * quantity, kind: measure.kind)
        let fraction = value >= 100 ? 0 : value >= 10 ? 1 : 2
        return number(value, fraction: fraction) + space + unit
    }

    /// Сумма в копейках: «10 руб.», «5 руб. 15 коп.», «25 коп.», «½ коп.».
    public static func money(kopecks: Double) -> String {
        if kopecks < 1 {
            if kopecks == 0.5 { return "½" + space + "коп." }
            if kopecks == 0.25 { return "¼" + space + "коп." }
            return number(kopecks, fraction: 2) + space + "коп."
        }
        let rubles = Int(kopecks / 100)
        let rest = kopecks - Double(rubles * 100)
        var parts: [String] = []
        if rubles > 0 { parts.append(number(Double(rubles), fraction: 0) + space + "руб.") }
        if rest >= 0.005 { parts.append(number(rest, fraction: rest < 10 ? 2 : 1) + space + "коп.") }
        return parts.joined(separator: " ")
    }

    /// Чем считали — словом после суммы.
    public static func currencyWord(_ currency: RealiaCurrency, year: Int?) -> String {
        switch currency {
        case .silver: "серебром"
        case .assign: "ассигнациями"
        case .credit: "кредитными билетами"
        case .gold: "золотом"
        case .paper: RealiaMoneyMath.paperIsAssignation(year: year) ? "ассигнациями" : "кредитными билетами"
        }
    }
}

// MARK: - Деньги

/// Деньги книги в серебре и примерно на наши. Год — год написания книги: автор
/// считал в деньгах своего времени, а не времени героев (у «Войны и мира» — 1860-е).
public enum RealiaMoneyMath {
    /// Бумажки звались ассигнациями до 1849 года, позже — кредитными билетами.
    static func paperIsAssignation(year: Int?) -> Bool { (year ?? 1840) <= 1849 }

    /// Сколько рублей ассигнациями давали за рубль серебром в год книги — грубо, по
    /// периодам: до 1786 года почти вровень, около 1800-го — полтора, в 1800-е — около
    /// двух, после 1811-го — три с половиной (в 1839 году этот курс закрепили).
    /// nil — год неизвестен.
    public static func assignationRate(year: Int?) -> Double? {
        guard let year else { return nil }
        switch year {
        case ..<1787: return 1
        case 1787...1800: return 1.5
        case 1801...1810: return 2
        default: return 3.5
        }
    }

    /// Номинал в копейках с учётом реформы 1897 года (империал — 15 рублей).
    public static func nominal(_ money: RealiaMoney, year: Int?) -> Double? {
        if let year, year >= 1897, let after = money.kopecks1897 { return after }
        return money.kopecks
    }

    /// Сумма в копейках серебром: ассигнации — по курсу года книги; кредитные
    /// билеты и золото — по номиналу (упрощение: кредитный рубль во второй половине
    /// века стоил меньше серебряного). nil — пересчитать не из чего.
    public static func silverKopecks(_ money: RealiaMoney, quantity: Double = 1, year: Int?) -> Double? {
        guard let nominal = nominal(money, year: year) else { return nil }
        let total = nominal * quantity
        switch money.currency {
        case .silver, .credit, .gold:
            return total
        case .assign:
            return assignationRate(year: year ?? 1839).map { total / $0 }
        case .paper:
            if paperIsAssignation(year: year) { return assignationRate(year: year ?? 1839).map { total / $0 } }
            return total
        }
    }

    /// Период цен, по которому считается оценка «на наши деньги».
    public enum Period: Sendable, Equatable {
        /// 1800–1855: ржаная мука около 45 коп. серебром за пуд.
        case firstHalf
        /// 1856–1895: мука 62–72 коп. за пуд.
        case secondHalf
        /// 1896–1930: чёрный хлеб 2,5–3 коп. за фунт (1913 год).
        case turnOfCentury

        /// Рубль серебром — столько нынешних рублей (осень 2026 года), нижняя и верхняя оценка.
        var rubleRange: ClosedRange<Double> {
            switch self {
            case .firstHalf: 2000...3000
            case .secondHalf: 1400...2100
            case .turnOfCentury: 1400...1800
            }
        }
    }

    /// Оценка: сколько примерно это стоило бы сегодня.
    public struct Estimate: Sendable, Equatable {
        public let low: Double
        public let high: Double
        public let period: Period
        /// Год книги неизвестен (или позже 1930-го) — взята первая половина XIX века.
        public let isAssumedPeriod: Bool

        /// «≈ 2 000–3 000 ₽».
        public var text: String {
            let space = RealiaConversion.space
            let lowText = RealiaConversion.number(low, fraction: low < 10 ? 1 : 0)
            let highText = RealiaConversion.number(high, fraction: high < 10 ? 1 : 0)
            return "≈" + space + (lowText == highText ? lowText : lowText + "–" + highText) + space + "₽"
        }
    }

    /// Период для года книги; nil — книга XVIII века: тогда цены и курс ассигнаций
    /// слишком разнятся, чтобы оценивать.
    public static func period(year: Int?) -> (period: Period, assumed: Bool)? {
        guard let year else { return (.firstHalf, true) }
        switch year {
        case ..<1800: return nil
        case 1800...1855: return (.firstHalf, false)
        case 1856...1895: return (.secondHalf, false)
        case 1896...1930: return (.turnOfCentury, false)
        default: return (.firstHalf, true)
        }
    }

    /// Сколько это примерно на наши деньги. Метод — по хлебу: сколько ржаной муки
    /// или хлеба можно было купить на эту сумму тогда и сколько это стоит сейчас.
    /// Это оценка с разбросом, а не курс.
    public static func estimate(silverKopecks kopecks: Double, year: Int?) -> Estimate? {
        guard kopecks > 0, let (period, assumed) = period(year: year) else { return nil }
        let rubles = kopecks / 100
        let range = period.rubleRange
        return Estimate(low: roundSignificant(rubles * range.lowerBound), high: roundSignificant(rubles * range.upperBound),
                        period: period, isAssumedPeriod: assumed)
    }

    /// Оценке не нужна точность: две значащие цифры (2 184 → 2 200, 27,3 → 27).
    static func roundSignificant(_ value: Double) -> Double {
        guard value > 0 else { return 0 }
        let magnitude = pow(10, floor(log10(value)) - 1)
        return (value / magnitude).rounded() * magnitude
    }
}
