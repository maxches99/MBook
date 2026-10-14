import Foundation

/// Что изменилось между двумя версиями книги (ADR-111) — то, что хранится и
/// показывается: главы новой версии с изменёнными абзацами, удалённые главы,
/// счётчики. Смещения — в тексте глав новой версии без переносов (как у
/// `ReadingLocator`); текст «было» хранится копией: старого файла после
/// обновления уже нет.
public struct VersionDiff: Codable, Sendable, Equatable {
    /// Растёт, когда меняется сравнение: старый кэш не читается.
    public static let currentFormat = 1

    public var format: Int
    /// SHA-256 файлов (`BookRecord.contentHash`) прежней и новой версии.
    public var oldHash: String
    public var newHash: String
    public var createdAt: Date
    /// Главы новой версии, в которых что-то изменилось, по порядку.
    public var chapters: [VersionChapterChange]
    /// Главы прежней версии, которых в новой нет.
    public var removed: [VersionRemovedChapter]
    public var stats: VersionDiffStats
    /// Сколько глав в новой версии — сверка с книгой, к которой пометки прикладываются.
    public var newChapterCount: Int

    public init(oldHash: String, newHash: String, createdAt: Date = Date(), chapters: [VersionChapterChange],
                removed: [VersionRemovedChapter], stats: VersionDiffStats, newChapterCount: Int) {
        format = Self.currentFormat
        self.oldHash = oldHash
        self.newHash = newHash
        // Целые секунды: дата пишется в ISO 8601 без долей, и прочитанное из кэша равно посчитанному.
        self.createdAt = Date(timeIntervalSince1970: createdAt.timeIntervalSince1970.rounded(.down))
        self.chapters = chapters
        self.removed = removed
        self.stats = stats
        self.newChapterCount = newChapterCount
    }

    /// Ничего, кроме мелких правок, — читателю нечего показывать.
    public var isEmpty: Bool { stats.significant == 0 }

    public func chapter(spine: Int) -> VersionChapterChange? {
        chapters.first { $0.spine == spine }
    }
}

/// Глава новой версии с изменениями.
public struct VersionChapterChange: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        /// Новая глава — её не было.
        case added
        /// Изменены отдельные абзацы.
        case changed
        /// Изменено больше половины текста.
        case rewritten
        /// Только мелкие правки: пунктуация.
        case minor
    }

    public var spine: Int
    /// Глава прежней версии, из которой эта получилась.
    public var oldSpine: Int?
    public var title: String
    /// Заголовок прежней главы, если он другой.
    public var oldTitle: String?
    public var kind: Kind
    /// Глава стоит не на своём прежнем месте среди остальных.
    public var moved: Bool
    /// Доля изменённого текста главы, 0…1.
    public var share: Double
    public var paragraphs: [VersionParagraphChange]
    public var id: Int { spine }

    public init(spine: Int, oldSpine: Int?, title: String, oldTitle: String? = nil, kind: Kind, moved: Bool = false,
                share: Double, paragraphs: [VersionParagraphChange]) {
        self.spine = spine
        self.oldSpine = oldSpine
        self.title = title
        self.oldTitle = oldTitle
        self.kind = kind
        self.moved = moved
        self.share = share
        self.paragraphs = paragraphs
    }
}

/// Кусок текста в абзаце: смещение и длина в UTF-16.
public struct VersionSpan: Codable, Sendable, Hashable {
    public var start: Int
    public var length: Int
    public var end: Int { start + length }

    public init(start: Int, length: Int) {
        self.start = start
        self.length = length
    }
}

/// Изменённый абзац новой версии.
public struct VersionParagraphChange: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        /// Поменялись отдельные слова.
        case modified
        /// Абзац на том же месте, но переписан больше чем наполовину.
        case rewritten
        /// Абзаца не было.
        case inserted
        /// Абзаца больше нет; `start` — где он стоял (начало следующего абзаца).
        case deleted
        /// Только пунктуация (и регистр не тронут) — по умолчанию не показывается.
        case minor
    }

    public var kind: Kind
    /// Абзац в тексте главы новой версии; у удалённого — длина 0.
    public var start: Int
    public var length: Int
    /// Текст прежнего абзаца — у всех, кроме вставленных.
    public var old: String?
    /// Удалённые слова в `old` (смещения от начала `old`).
    public var oldMarks: [VersionSpan]
    /// Вставленные слова — смещения в тексте главы новой версии.
    public var newMarks: [VersionSpan]

    public init(kind: Kind, start: Int, length: Int, old: String? = nil, oldMarks: [VersionSpan] = [], newMarks: [VersionSpan] = []) {
        self.kind = kind
        self.start = start
        self.length = length
        self.old = old
        self.oldMarks = oldMarks
        self.newMarks = newMarks
    }

    public var end: Int { start + length }
    public var isMinor: Bool { kind == .minor }
}

/// Глава прежней версии, которой в новой нет.
public struct VersionRemovedChapter: Codable, Sendable, Hashable, Identifiable {
    public var oldSpine: Int
    public var title: String
    /// Начало текста — чтобы было понятно, что ушло.
    public var preview: String
    public var length: Int
    /// Глава новой версии, перед которой она стояла (nil — была последней).
    public var before: Int?
    public var id: Int { oldSpine }

    public init(oldSpine: Int, title: String, preview: String, length: Int, before: Int?) {
        self.oldSpine = oldSpine
        self.title = title
        self.preview = preview
        self.length = length
        self.before = before
    }
}

/// Счётчики для сводки.
public struct VersionDiffStats: Codable, Sendable, Equatable {
    public var addedChapters = 0
    public var removedChapters = 0
    public var changedChapters = 0
    public var rewrittenChapters = 0
    public var movedChapters = 0
    public var renamedChapters = 0
    public var modifiedParagraphs = 0
    public var rewrittenParagraphs = 0
    public var insertedParagraphs = 0
    public var deletedParagraphs = 0
    public var minorEdits = 0
    /// Знаков прибавилось и ушло (вставленные и удалённые абзацы и слова).
    public var addedCharacters = 0
    public var removedCharacters = 0

    public init() {}

    /// Изменений, заметных читателю: всё, кроме мелких правок.
    public var significant: Int {
        addedChapters + removedChapters + movedChapters + renamedChapters + modifiedParagraphs + rewrittenParagraphs
            + insertedParagraphs + deletedParagraphs
    }
}
