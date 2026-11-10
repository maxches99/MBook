import Foundation

/// Почему книга в выдаче «Что почитать» (ADR-121) — одна строка человеческим языком.
/// Причина — данные (дни, проценты, код языка), текст собирается при показе: у тысяч
/// кандидатов строки не нужны, нужны у пяти карточек. Дни посчитаны при выдаче — причина
/// не меняется, пока карточка на экране.
public enum ReadNextReason: Hashable, Sendable {
    /// Стоит срок «дочитать к» (ADR-088).
    case deadline(Date)
    /// Следующая непрочитанная в цикле, который вы читаете.
    case nextInSeries(series: String)
    /// Первая на полке книга цикла, который вы ещё не начинали («из цикла»).
    case seriesStart(series: String)
    /// Брошенная: «бросили на 34 % полгода назад», глава, где остановились. Дней нет —
    /// неизвестно, когда открывали.
    case abandoned(percent: Int, days: Int?, chapter: String?)
    /// Начатая недавно («продолжить начатое»).
    case inProgress(percent: Int, chapter: String?)
    /// Похожа на книгу с вашей оценкой 4–5: жанры, теги или аннотация.
    case similar(title: String, rating: Int, genre: String?)
    /// Того же автора, что книга с вашей оценкой 4–5.
    case sameAuthor(title: String, rating: Int)
    /// Дочитаете за выбранное время.
    case finishFits(minutes: Int)
    /// До конца главы — за выбранное время.
    case chapterFits(minutes: Int)
    /// «Полегче» и «посерьёзнее» — с тем, почему так: жанр, вид, язык. Без объяснения
    /// причины нет: «серьёзное чтение» само по себе ничего не говорит.
    case light(String)
    case serious(String)
    /// «Покороче»: читать всего столько.
    case short(minutes: Int)
    /// Книга на иностранном (код языка) и насколько она вам трудна (ADR-087).
    case foreign(language: String, level: ReadingDifficulty?)
    /// Сколько дней назад добавили на полку.
    case added(days: Int)

    public var text: String {
        switch self {
        case .deadline(let date):
            return String(localized: "дочитать к \(ReadNextText.day(date))")
        case .nextInSeries(let series):
            return String(localized: "следующая в цикле «\(series)»")
        case .seriesStart(let series):
            return String(localized: "из цикла «\(series)» — первая на полке")
        case .abandoned(let percent, let days, let chapter):
            let ago = days.map(ReadNextText.ago(days:)) ?? String(localized: "давно")
            if let chapter {
                return String(localized: "бросили на \(percent) % \(ago) — остановились в главе «\(chapter)»")
            }
            return String(localized: "бросили на \(percent) % \(ago)")
        case .inProgress(let percent, let chapter):
            if let chapter { return String(localized: "прочитано \(percent) %, сейчас глава «\(chapter)»") }
            return String(localized: "прочитано \(percent) %")
        case .similar(let title, let rating, let genre):
            if let genre { return String(localized: "похожа на «\(title)» (\(genre)), которой вы поставили \(rating)") }
            return String(localized: "похожа на «\(title)», которой вы поставили \(rating)")
        case .sameAuthor(let title, let rating):
            return String(localized: "того же автора, что и «\(title)», которой вы поставили \(rating)")
        case .finishFits(let minutes):
            return String(localized: "дочитаете за ~\(ReadNextText.duration(minutes: minutes))")
        case .chapterFits(let minutes):
            return String(localized: "до конца главы ~\(ReadNextText.duration(minutes: minutes))")
        case .light(let label):
            return String(localized: "лёгкое чтение: \(label)")
        case .serious(let label):
            return String(localized: "серьёзное чтение: \(label)")
        case .short(let minutes):
            return String(localized: "всего ~\(ReadNextText.duration(minutes: minutes)) чтения")
        case .foreign(let code, let level):
            let language = Locale.current.localizedString(forLanguageCode: code) ?? code
            if let level { return String(localized: "язык — \(language), для вас \(level.title)") }
            return String(localized: "язык — \(language)")
        case .added(let days):
            return String(localized: "добавили \(ReadNextText.ago(days: days))")
        }
    }

    /// Значок строки причины.
    public var symbol: String {
        switch self {
        case .deadline: "calendar.badge.clock"
        case .nextInSeries, .seriesStart: "square.stack"
        case .abandoned: "bookmark"
        case .inProgress: "book"
        case .similar: "heart"
        case .sameAuthor: "person"
        case .finishFits, .chapterFits, .short: "clock"
        case .light: "leaf"
        case .serious: "brain.head.profile"
        case .foreign: "globe"
        case .added: "tray.and.arrow.down"
        }
    }
}

/// Календарные дни по местному времени — номером дня, без календарной арифметики: у подбора
/// тысячи дат, а `Calendar` на каждую — треть времени выдачи. Граница дня — местная полночь,
/// поэтому разница номеров и есть число полуночей между датами, переход на летнее время учтён
/// смещением пояса на саму дату.
struct DayCounter: Sendable {
    let zone: TimeZone
    let today: Int

    init(now: Date, calendar: Calendar) {
        // Неизменный пояс: «текущий» на каждый запрос смещения заметно медленнее.
        zone = TimeZone(identifier: calendar.timeZone.identifier) ?? calendar.timeZone
        today = Self.number(now, zone)
    }

    static func number(_ date: Date, _ zone: TimeZone) -> Int {
        Int(((date.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: date))) / 86400).rounded(.down))
    }

    /// Сколько дней назад; будущее — ноль.
    func since(_ date: Date) -> Int { max(today - Self.number(date, zone), 0) }

    func isToday(_ date: Date) -> Bool { Self.number(date, zone) == today }
}

/// Тексты причин: давность, длительность, день — без числительных, которым нужны
/// формы множественного числа («5 дн. назад», «3 мес. назад»), как у умных полок.
public enum ReadNextText {
    /// Сколько прошло: «сегодня», «вчера», «5 дн. назад», «3 нед. назад», «полгода назад», «2 г. назад».
    public static func ago(days: Int) -> String {
        switch days {
        case ..<1: return String(localized: "сегодня")
        case 1: return String(localized: "вчера")
        case 2..<14: return String(localized: "\(days) дн. назад")
        case 14..<56: return String(localized: "\(days / 7) нед. назад")
        case 56..<151, 241..<365: return String(localized: "\(Int((Double(days) / 30.4).rounded())) мес. назад")
        case 151..<241: return String(localized: "полгода назад")
        case 365..<546: return String(localized: "год назад")
        case 546..<730: return String(localized: "полтора года назад")
        default: return String(localized: "\(days / 365) г. назад")
        }
    }

    /// Календарных дней между датами (вчера вечером — один день).
    public static func days(from start: Date, to end: Date, calendar: Calendar) -> Int {
        DayCounter(now: end, calendar: calendar).since(start)
    }

    /// Минуты для причины: до 20 — как есть, дальше — до 5, после часа — до 10, после трёх — до получаса.
    public static func rounded(minutes: Double) -> Int {
        guard minutes.isFinite else { return 0 }
        let value = max(minutes, 1)
        let step: Double = value <= 20 ? 1 : value <= 60 ? 5 : value <= 180 ? 10 : 30
        return Int((value / step).rounded() * step)
    }

    /// «25 мин», «1 ч 20 мин».
    public static func duration(minutes: Int) -> String {
        ReadingStats.duration(Double(minutes) * 60)
    }

    /// «12 ноября».
    public static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("dMMMM")
        return formatter.string(from: date)
    }
}
