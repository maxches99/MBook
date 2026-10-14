import Foundation
import MBookDomain

/// Активное чтение нон-фикшна (ADR-110): вопросы в конце главы, карта аргументов,
/// возврат к неусвоенному. Здесь — чистые типы и то, что хранится в файле книги.

// MARK: - Якорь

/// Место в тексте главы: абзац, на который опирается вопрос или узел карты.
/// Единицы — те же, что у `ReadingLocator`: UTF-16 текста главы без мягких переносов.
public struct TextAnchor: Codable, Hashable, Sendable {
    public var spine: Int
    public var offset: Int
    public var length: Int

    public init(spine: Int, offset: Int, length: Int) {
        self.spine = spine
        self.offset = max(0, offset)
        self.length = max(0, length)
    }

    public var locator: ReadingLocator {
        ReadingLocator(spineIndex: spine, characterOffset: offset)
    }

    public var end: Int { offset + length }
}

// MARK: - Вопросы

/// Тип вопроса: на факт, на понимание связи, на применение.
public enum QuizKind: String, Codable, CaseIterable, Sendable {
    case fact, connection, application

    public var title: String {
        switch self {
        case .fact: String(localized: "Факт")
        case .connection: String(localized: "Связь")
        case .application: String(localized: "Применение")
        }
    }
}

/// Вопрос по главе: текст, ожидаемый ответ и абзац-источник с якорем.
/// Вопросов без якоря не бывает — такие отбрасываются при разборе ответа модели.
public struct QuizQuestion: Codable, Hashable, Identifiable, Sendable {
    /// Устойчивый id: глава и текст вопроса. Повторная генерация того же вопроса
    /// не плодит дубликатов.
    public var id: String
    public var kind: QuizKind
    public var text: String
    /// Ответ по тексту — для оценки и «Ответ по тексту» после попытки.
    public var answer: String
    public var anchor: TextAnchor
    /// Абзац-источник целиком (или окно вокруг цитаты, если абзац огромный):
    /// повторение через неделю показывает его без открытия книги.
    public var source: String

    public init(kind: QuizKind, text: String, answer: String, anchor: TextAnchor, source: String) {
        self.id = Self.id(spine: anchor.spine, text: text)
        self.kind = kind
        self.text = text
        self.answer = answer
        self.anchor = anchor
        self.source = source
    }

    public var spine: Int { anchor.spine }

    /// FNV-1a: `Hasher` со случайным зерном, а id должен жить между запусками.
    static func id(spine: Int, text: String) -> String {
        let key = "\(spine)|" + text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let hash = key.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return String(hash, radix: 16)
    }
}

/// Оценка ответа.
public enum QuizVerdict: String, Codable, CaseIterable, Sendable {
    case correct, partial, wrong

    public var title: String {
        switch self {
        case .correct: String(localized: "Верно")
        case .partial: String(localized: "Частично")
        case .wrong: String(localized: "Неверно")
        }
    }

    /// Доля понимания: частично — половина.
    public var score: Double {
        switch self {
        case .correct: 1
        case .partial: 0.5
        case .wrong: 0
        }
    }
}

/// Одна попытка ответа.
public struct QuizAttempt: Codable, Hashable, Sendable {
    public var answer: String
    public var verdict: QuizVerdict
    /// Короткое объяснение модели; при самооценке — пусто.
    public var explanation: String
    public var at: Date
    /// Попытка из повторения, а не в конце главы.
    public var isReview: Bool
    public var byVoice: Bool

    public init(answer: String, verdict: QuizVerdict, explanation: String, at: Date, isReview: Bool = false, byVoice: Bool = false) {
        self.answer = answer
        self.verdict = verdict
        self.explanation = explanation
        self.at = at
        self.isReview = isReview
        self.byVoice = byVoice
    }
}

/// Вопрос с историей: попытки, расписание повторения, пропуск.
public struct QuizRecord: Codable, Hashable, Identifiable, Sendable {
    public var question: QuizQuestion
    public var attempts: [QuizAttempt]
    /// Расписание повторения (SM-2 словарика, ADR-039). nil — в повторении нет:
    /// ответил верно с первого раза или ещё не отвечал.
    public var card: ReviewCard?
    public var skipped: Bool

    public init(question: QuizQuestion, attempts: [QuizAttempt] = [], card: ReviewCard? = nil, skipped: Bool = false) {
        self.question = question
        self.attempts = attempts
        self.card = card
        self.skipped = skipped
    }

    public var id: String { question.id }

    /// Первая оценка — по ней считается понимание главы.
    public var firstVerdict: QuizVerdict? { attempts.first { !$0.isReview }?.verdict ?? attempts.first?.verdict }
    public var lastVerdict: QuizVerdict? { attempts.last?.verdict }
    public var isAnswered: Bool { !attempts.isEmpty }
    public var isOpen: Bool { attempts.isEmpty && !skipped }
}

/// Вопросы одной главы.
public struct ChapterQuiz: Codable, Hashable, Identifiable, Sendable {
    public var spine: Int
    public var title: String
    public var questions: [QuizRecord]
    /// Когда карточку «Проверь себя» показали.
    public var presentedAt: Date?
    /// Карточку закрыли, не ответив, — второй раз сама не всплывает.
    public var dismissed: Bool

    public init(spine: Int, title: String, questions: [QuizRecord], presentedAt: Date? = nil, dismissed: Bool = false) {
        self.spine = spine
        self.title = title
        self.questions = questions
        self.presentedAt = presentedAt
        self.dismissed = dismissed
    }

    public var id: Int { spine }

    public var isComplete: Bool { questions.allSatisfy { !$0.isOpen } }
}

// MARK: - Состояние книги

/// Всё активное чтение книги — один файл рядом с книгой (`active-reading.json`).
/// Вопросы и карты копируются сюда из кэша при показе: кэш расходный, а
/// повторение и экспорт должны пережить его очистку.
public struct ActiveReadingState: Codable, Hashable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    /// nil — читатель ещё не решал; предложение по жанру показывается только тогда.
    public var isEnabled: Bool?
    /// «Не надо» на предложении — больше не предлагать.
    public var suggestionDismissed: Bool
    /// Язык вопросов (код): на нём оценивается ответ при повторении вне книги.
    public var language: String?
    public var chapters: [ChapterQuiz]
    public var maps: [ArgumentMap]
    /// Дочитанные главы: только по ним показываются вопросы и карта.
    public var finished: Set<Int>

    public init(isEnabled: Bool? = nil, suggestionDismissed: Bool = false, language: String? = nil,
                chapters: [ChapterQuiz] = [], maps: [ArgumentMap] = [], finished: Set<Int> = []) {
        version = Self.currentVersion
        self.isEnabled = isEnabled
        self.suggestionDismissed = suggestionDismissed
        self.language = language
        self.chapters = chapters
        self.maps = maps
        self.finished = finished
    }

    public var isOn: Bool { isEnabled == true }

    /// Экспортировать нечего: ни одного ответа и ни одной непустой карты.
    public var isEmpty: Bool {
        records.allSatisfy { !$0.isAnswered } && maps.allSatisfy(\.isEmpty)
    }

    public func chapter(_ spine: Int) -> ChapterQuiz? { chapters.first { $0.spine == spine } }

    public func map(_ spine: Int) -> ArgumentMap? { maps.first { $0.spine == spine } }

    public var records: [QuizRecord] { chapters.flatMap(\.questions) }

    public func record(_ id: String) -> QuizRecord? { records.first { $0.id == id } }

    /// Положить вопросы главы. Уже отвеченные не теряются: вопрос с тем же id
    /// сохраняет историю, новые добавляются.
    public mutating func setQuestions(_ questions: [QuizQuestion], spine: Int, title: String) {
        if let index = chapters.firstIndex(where: { $0.spine == spine }) {
            var chapter = chapters[index]
            let existing = Dictionary(chapter.questions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let fresh = questions.map { existing[$0.id] ?? QuizRecord(question: $0) }
            let freshIDs = Set(fresh.map(\.id))
            // Отвеченные старые вопросы, которых нет в новой выдаче, остаются.
            let kept = chapter.questions.filter { $0.isAnswered && !freshIDs.contains($0.id) }
            chapter.questions = fresh + kept
            chapter.title = title
            chapters[index] = chapter
        } else {
            chapters.append(ChapterQuiz(spine: spine, title: title, questions: questions.map { QuizRecord(question: $0) }))
            chapters.sort { $0.spine < $1.spine }
        }
    }

    public mutating func setMap(_ map: ArgumentMap) {
        if let index = maps.firstIndex(where: { $0.spine == map.spine }) {
            maps[index] = map
        } else {
            maps.append(map)
            maps.sort { $0.spine < $1.spine }
        }
    }

    /// Изменить вопрос по id.
    public mutating func update(_ id: String, _ change: (inout QuizRecord) -> Void) {
        for c in chapters.indices {
            if let q = chapters[c].questions.firstIndex(where: { $0.id == id }) {
                change(&chapters[c].questions[q])
                return
            }
        }
    }

    /// Ответ на вопрос: попытка и расписание. Первый ответ ставит вопрос в
    /// повторение (или не ставит, если верно), ответ при повторении двигает срок.
    public mutating func recordAnswer(_ id: String, answer: String, verdict: QuizVerdict, explanation: String,
                                      at now: Date, byVoice: Bool = false, calendar: Calendar = .current) {
        update(id) { record in
            let isReview = record.isAnswered
            record.attempts.append(QuizAttempt(answer: answer, verdict: verdict, explanation: explanation, at: now,
                                               isReview: isReview, byVoice: byVoice))
            record.skipped = false
            if !isReview {
                record.card = ComprehensionReview.schedule(after: verdict, at: now, calendar: calendar)
            } else if let card = record.card {
                record.card = ComprehensionReview.reviewed(card, verdict: verdict, at: now, calendar: calendar)
            }
        }
    }

    public mutating func updateChapter(_ spine: Int, _ change: (inout ChapterQuiz) -> Void) {
        guard let index = chapters.firstIndex(where: { $0.spine == spine }) else { return }
        change(&chapters[index])
    }

    // MARK: Файл

    /// Нет файла или он испорчен — пустое состояние: активное чтение не решено.
    public static func decode(_ data: Data?) -> ActiveReadingState {
        guard let data, let state = try? ActiveReadingCoding.decoder.decode(ActiveReadingState.self, from: data) else {
            return ActiveReadingState()
        }
        return state
    }

    public func encoded() -> Data? {
        try? ActiveReadingCoding.encoder.encode(self)
    }
}

enum ActiveReadingCoding {
    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        return decoder
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}
