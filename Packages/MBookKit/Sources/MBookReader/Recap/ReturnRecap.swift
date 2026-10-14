import Foundation
import MBookLibrary
import MBookTypeset

/// «Напомнить перед чтением» (ADR-089): настройки устройства. Порог — сколько
/// дней без книги считается перерывом; 0 — не напоминать.
public enum ReturnRecapSettings {
    /// Варианты порога в днях; 0 — выключено.
    public static let choices = [0, 3, 7, 14, 30]
    public static let defaultDays = 7

    static let daysKey = "returnRecap.days"
    static let notifyKey = "returnRecap.notify"

    public static var days: Int {
        get {
            let stored = UserDefaults.standard.object(forKey: daysKey) as? Int ?? defaultDays
            return choices.contains(stored) ? stored : defaultDays
        }
        set { UserDefaults.standard.set(newValue, forKey: daysKey) }
    }

    /// Уведомление «Давно не читали…». По умолчанию выключено.
    public static var notifies: Bool {
        get { UserDefaults.standard.bool(forKey: notifyKey) }
        set { UserDefaults.standard.set(newValue, forKey: notifyKey) }
    }
}

/// Сколько книгу не читали.
public enum ReturnGap {
    /// Когда книгу читали в последний раз: конец последней сессии этой книги на
    /// этом устройстве или время места чтения (своё или пришедшее с другого
    /// устройства — тогда это время того чтения) — что позже. Открыть и закрыть
    /// книгу, не читая, — не чтение: пустые сессии не пишутся, место не сдвигается.
    /// Сессии, начатые с `now` и позже, — это уже нынешнее открытие. Ни сессий, ни
    /// времени места (записи старых версий) — время последнего открытия.
    public static func lastRead(
        bookID: UUID, sessions: [ReadingSession], progressUpdatedAt: Date?, openedAt: Date?, before now: Date
    ) -> Date? {
        let session = sessions.lazy
            .filter { $0.bookID == bookID && $0.startedAt < now }
            .map { min($0.endedAt, now) }
            .max()
        let progress = progressUpdatedAt.flatMap { $0 < now ? $0 : nil }
        if let latest = [session, progress].compactMap({ $0 }).max() { return latest }
        return openedAt.flatMap { $0 < now ? $0 : nil }
    }

    /// Календарных дней между датами: вчера вечером — 1, а не 0.
    public static func days(from start: Date, to end: Date, calendar: Calendar = .current) -> Int {
        let a = calendar.startOfDay(for: start)
        let b = calendar.startOfDay(for: end)
        return max(calendar.dateComponents([.day], from: a, to: b).day ?? 0, 0)
    }

    public static func isLongBreak(days: Int, threshold: Int) -> Bool {
        threshold > 0 && days >= threshold
    }

    /// Когда напомнить уведомлением: через `threshold` дней после чтения, в тот
    /// же час, в который читали, но не ночью — между 9 и 21 часом.
    public static func reminderDate(after lastRead: Date, threshold: Int, calendar: Calendar = .current) -> Date? {
        guard threshold > 0, let day = calendar.date(byAdding: .day, value: threshold, to: lastRead) else { return nil }
        let hour = min(max(calendar.component(.hour, from: lastRead), 9), 21)
        return calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day)
    }
}

/// Карточка «Вы не открывали книгу 12 дней». Всё на ней — только из прочитанного.
public struct ReturnRecapCard: Sendable, Equatable {
    /// Кто встречался недавно — с «Кто это?»: где впервые появился.
    public struct Person: Sendable, Equatable, Identifiable {
        public let name: String
        public let stem: String
        /// Упоминаний в последних прочитанных страницах.
        public let recent: Int
        public let firstSpine: Int
        public let firstOffset: Int
        /// Глава первого упоминания и строчка оттуда.
        public var firstChapter = ""
        public var firstSnippet = ""
        public var id: String { stem }
    }

    /// Цитата или заметка читателя рядом с местом чтения.
    public struct Note: Sendable, Equatable, Identifiable {
        public let id: UUID
        public let text: String
        public let note: String?
        public let chapter: String
    }

    public enum Summary: Sendable, Equatable {
        /// Модели на этом устройстве нет — о пересказе молчим.
        case none
        case preparing
        case ready(String)
        /// Модель есть, но пересказа не будет — честная причина.
        case unavailable(String)
    }

    public var days: Int
    public var chapterTitle: String
    /// Последний прочитанный абзац (или два, если он короткий).
    public var lastParagraphs: String
    public var people: [Person]
    public var notes: [Note]
    public var summary: Summary
    /// Имена ещё считаются: в первый раз словарь имён строится по всей книге.
    public var isLoadingPeople: Bool

    public init(days: Int, chapterTitle: String, lastParagraphs: String = "", people: [Person] = [],
                notes: [Note] = [], summary: Summary = .none, isLoadingPeople: Bool = false) {
        self.days = days
        self.chapterTitle = chapterTitle
        self.lastParagraphs = lastParagraphs
        self.people = people
        self.notes = notes
        self.summary = summary
        self.isLoadingPeople = isLoadingPeople
    }

    /// Показывать нечего: ни текста, ни цитат, ни имён, ни пересказа.
    public var isEmpty: Bool {
        guard lastParagraphs.isEmpty, people.isEmpty, notes.isEmpty, !isLoadingPeople else { return false }
        switch summary {
        case .ready, .preparing: return false
        case .none, .unavailable: return true
        }
    }
}

/// Из чего собирается карточка. Граница — место чтения: ни одного знака дальше
/// него сюда не попадает.
public enum ReturnRecapBuilder {
    /// Сколько последних прочитанных знаков смотреть, кто там встречался.
    static let recentWindow = 20_000
    static let wideWindow = 80_000
    static let paragraphLimit = 600

    public typealias ChapterText = @Sendable (Int) async -> String

    /// Последний абзац перед `stop`; короткий — вместе с предыдущим. Если место —
    /// в самом начале главы, то конец предыдущей главы с текстом.
    public static func lastParagraphs(before stop: RecapLimit, text: ChapterText) async -> (text: String, spine: Int)? {
        for spine in stop.chaptersBackward().prefix(4) {
            let full = await text(spine)
            if let part = RecapText.readPart(of: full, spineIndex: spine, limit: stop) {
                let paragraphs = lastParagraphs(of: part)
                if !paragraphs.isEmpty { return (paragraphs, spine) }
            }
        }
        return nil
    }

    /// Последние абзацы строки: один, а если он короче 250 знаков — ещё и
    /// предыдущий. Длиннее `paragraphLimit` — хвост с начала слова.
    public static func lastParagraphs(of text: String) -> String {
        let paragraphs = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard var result = paragraphs.last else { return "" }
        if result.count < 250, paragraphs.count > 1 {
            result = paragraphs[paragraphs.count - 2] + "\n" + result
        }
        if (result as NSString).length > paragraphLimit {
            result = RecapText.tail(result, length: paragraphLimit)
        }
        return result
    }

    /// Цитаты и заметки, целиком лежащие до места чтения, ближайшие к нему первыми.
    public static func notes(_ highlights: [Highlight], upTo limit: RecapLimit, max: Int = 3,
                             title: (Int) -> String) -> [ReturnRecapCard.Note] {
        highlights
            .filter { limit.contains(spine: $0.spineIndex, start: $0.startOffset, end: $0.endOffset) }
            .sorted { ($0.spineIndex, $0.startOffset) > ($1.spineIndex, $1.startOffset) }
            .prefix(max)
            .map { highlight in
                let text = highlight.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let short = text.count > 220 ? String(text.prefix(220)) + "…" : text
                let note = highlight.note?.trimmingCharacters(in: .whitespacesAndNewlines)
                return ReturnRecapCard.Note(id: highlight.id, text: short, note: note?.isEmpty == false ? note : nil,
                                            chapter: title(highlight.spineIndex))
            }
    }

    /// Прочитанный текст перед границей — последние `length` знаков, по главам назад.
    static func recentText(upTo limit: RecapLimit, length: Int, text: ChapterText) async -> String {
        var parts: [String] = []
        var total = 0
        for spine in limit.chaptersBackward() where total < length {
            let full = await text(spine)
            if let part = RecapText.readPart(of: full, spineIndex: spine, limit: limit) {
                parts.insert(part, at: 0)
                total += (part as NSString).length
            }
        }
        let joined = parts.joined(separator: "\n") as NSString
        guard joined.length > length else { return joined as String }
        var start = joined.length - length
        if UTF16.isTrailSurrogate(joined.character(at: start)) { start += 1 }
        return joined.substring(from: start)
    }

    /// Сколько раз имена встречаются в тексте: слово с заглавной, основа как у
    /// словаря имён; падежная форма с основой длиннее на одну-две буквы — то же имя.
    static func mentionCounts(of entries: [NameIndex.Entry], in text: String) -> [String: Int] {
        let pattern = try! NSRegularExpression(pattern: #"\p{Lu}[\p{L}’'\-]*"#)
        let string = text as NSString
        var words: [String: Int] = [:]
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: string.length)) {
            let word = string.substring(with: match.range).trimmingCharacters(in: CharacterSet(charactersIn: "-’'"))
            guard word.count >= 2 else { continue }
            words[BookSearch.stem(word).lowercased(), default: 0] += 1
        }
        var result: [String: Int] = [:]
        for entry in entries {
            let stem = entry.stem.lowercased()
            let count = words.reduce(0) { sum, item in
                item.key.hasPrefix(stem) && item.key.count - stem.count <= 2 ? sum + item.value : sum
            }
            if count > 0 { result[entry.stem] = count }
        }
        return result
    }

    /// Кто встречался в последних прочитанных страницах — по числу упоминаний там.
    /// Только имена, впервые появившиеся до места чтения; частота — по прочитанному,
    /// а не по всей книге (иначе вперёд вылез бы герой, который станет главным позже).
    /// Мало имён рядом — окно шире.
    public static func people(_ names: [NameIndex.Entry], upTo limit: RecapLimit, max: Int = 5,
                              text: ChapterText) async -> [ReturnRecapCard.Person] {
        // По маршруту первое упоминание бывает в непрочитанной главе: имя берём, если оно
        // есть в прочитанном недавно тексте, — это проверяет счёт упоминаний ниже.
        let known = limit.route != nil ? names : names.filter { ($0.firstSpine, $0.firstOffset) < (limit.spineIndex, limit.offset) }
        guard !known.isEmpty else { return [] }
        var picked: [ReturnRecapCard.Person] = []
        for window in [recentWindow, wideWindow] {
            let recent = await recentText(upTo: limit, length: window, text: text)
            let counts = mentionCounts(of: known, in: recent)
            picked = known
                .compactMap { entry -> ReturnRecapCard.Person? in
                    guard let count = counts[entry.stem], count >= 2 else { return nil }
                    return ReturnRecapCard.Person(name: entry.name, stem: entry.stem, recent: count,
                                                  firstSpine: entry.firstSpine, firstOffset: entry.firstOffset)
                }
                .sorted { ($0.recent, $1.name) > ($1.recent, $0.name) }
                .prefix(max)
                .map { $0 }
            if picked.count >= 3 { break }
        }
        return picked
    }

    /// Строчка с первым упоминанием — как в «Кто это?», но обрезанная по месту чтения.
    public static func snippet(in chapterText: String, at offset: Int, spine: Int, limit: RecapLimit) -> String {
        var offset = offset
        let part: String
        if let route = limit.route {
            // По маршруту — только прочитанный кусок вокруг упоминания, смещение — в нём.
            guard let slice = route.slice(of: chapterText, spine: spine, around: offset) else { return "" }
            part = slice.text
            offset = slice.offset
        } else {
            guard let read = RecapText.readPart(of: chapterText, spineIndex: spine, limit: limit) else { return "" }
            part = read
        }
        let string = part as NSString
        guard offset < string.length else { return "" }
        var start = max(0, offset - 70)
        var end = min(string.length, offset + 150)
        // С начала слова и до конца слова, в пределах абзаца.
        let before = string.rangeOfCharacter(from: .newlines, options: .backwards, range: NSRange(location: start, length: offset - start))
        if before.location != NSNotFound { start = before.location + 1 } else if start > 0 {
            let space = string.range(of: " ", range: NSRange(location: start, length: offset - start))
            if space.location != NSNotFound { start = space.location + 1 }
        }
        let after = string.rangeOfCharacter(from: .newlines, range: NSRange(location: offset, length: end - offset))
        if after.location != NSNotFound { end = after.location } else if end < string.length {
            let space = string.range(of: " ", options: .backwards, range: NSRange(location: offset, length: end - offset))
            if space.location != NSNotFound { end = space.location }
        }
        if start > 0, UTF16.isTrailSurrogate(string.character(at: start)) { start += 1 }
        if end < string.length, end > start, UTF16.isTrailSurrogate(string.character(at: end)) { end -= 1 }
        guard end > start else { return "" }
        let body = string.substring(with: NSRange(location: start, length: end - start)).trimmingCharacters(in: .whitespacesAndNewlines)
        return (start > 0 && before.location == NSNotFound ? "…" : "") + body + (end < string.length && after.location == NSNotFound ? "…" : "")
    }
}
