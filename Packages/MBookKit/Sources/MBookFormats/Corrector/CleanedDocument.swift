import Foundation
import MBookDomain

/// Книга с исправленным текстом (ADR-109): производный слой поверх документа файла.
/// Главы те же и в том же порядке, меняется только их содержимое — поэтому оглавление,
/// ссылки и сноски работают как в файле. Файл книги не меняется; выключили тумблеры —
/// открывается документ файла.
public final class CleanedDocument: BookDocument, @unchecked Sendable {
    public let base: any BookDocument
    public let cleaner: TextCleaner
    public let toc: [TOCEntry]
    private let lock = NSLock()
    private var chapters: [Int: DocumentNode] = [:]
    private var notes: [String: DocumentNode] = [:]
    /// Глав в памяти не больше стольких: читалка держит соседние, поиск идёт подряд.
    private static let cacheLimit = 6

    public var metadata: BookMetadata { base.metadata }
    public var layout: BookLayout { base.layout }
    public var pageProgression: PageProgression { base.pageProgression }
    public var spine: [SpineItem] { base.spine }
    public var spineVersion: Int { base.spineVersion }
    public var footnotes: [String: DocumentNode] {
        base.footnotes.mapValues { node in
            var tally = CleanupTally()
            return cleaner.clean(node, tally: &tally)
        }
    }

    public init(base: any BookDocument, cleaner: TextCleaner) {
        self.base = base
        self.cleaner = cleaner
        func clean(_ entries: [TOCEntry]) -> [TOCEntry] {
            entries.map { entry in
                var tally = CleanupTally()
                return TOCEntry(id: entry.id, title: cleaner.clean(text: entry.title, tally: &tally), spineIndex: entry.spineIndex,
                                anchor: entry.anchor, level: entry.level, children: clean(entry.children))
            }
        }
        toc = clean(base.toc)
    }

    /// Применить тумблеры к книге; пустой набор — книга как есть. Частоты слов для
    /// переносов и «rn» собираются по всей книге (у ленивых EPUB — проход по главам).
    public static func open(base: any BookDocument, options: TextCleanupOptions?,
                            isWord: (@Sendable (String) -> Bool)? = nil) async -> any BookDocument {
        guard let options, !options.isEmpty, base.layout == .reflowable else { return base }
        var dictionary = OCRConfusables.Dictionary(isWord: isWord)
        if options.unwrapLines || options.ocrFixes {
            var texts: [String] = []
            for item in base.spine {
                if let node = try? await base.content(of: item) { texts.append(contentsOf: TextRewriting.blockTexts(node)) }
            }
            dictionary.frequencies = TextRewriting.frequencies(texts)
        }
        return CleanedDocument(base: base, cleaner: TextCleaner(options: options, language: base.metadata.language, dictionary: dictionary))
    }

    public func content(of item: SpineItem) async throws -> DocumentNode {
        if let cached = lock.withLock({ chapters[item.index] }) { return cached }
        let node = try await base.content(of: item)
        var tally = CleanupTally()
        let cleaned = cleaner.clean(node, tally: &tally)
        lock.withLock {
            if chapters.count >= Self.cacheLimit { chapters.removeAll() }
            chapters[item.index] = cleaned
        }
        return cleaned
    }

    public func resource(_ ref: ResourceRef) async throws -> Data {
        try await base.resource(ref)
    }

    public func footnote(_ id: String) async -> DocumentNode? {
        if let cached = lock.withLock({ notes[id] }) { return cached }
        guard let node = await base.footnote(id) else { return nil }
        var tally = CleanupTally()
        let cleaned = cleaner.clean(node, tally: &tally)
        lock.withLock { notes[id] = cleaned }
        return cleaned
    }

    public func resolveLink(_ target: String) -> LinkLocation? {
        base.resolveLink(target)
    }

    /// Предпросмотр: сколько правок какого вида по всей книге и примеры «было / стало».
    public static func preview(base: any BookDocument, options: TextCleanupOptions,
                               isWord: (@Sendable (String) -> Bool)? = nil,
                               progress: (@Sendable (Double) -> Void)? = nil) async -> CleanupTally {
        var tally = CleanupTally(collectsExamples: true)
        guard !options.isEmpty, base.layout == .reflowable else { return tally }
        var nodes: [DocumentNode] = []
        for item in base.spine {
            if let node = try? await base.content(of: item) { nodes.append(node) }
        }
        var dictionary = OCRConfusables.Dictionary(isWord: isWord)
        if options.unwrapLines || options.ocrFixes { dictionary.frequencies = TextRewriting.frequencies(nodes.flatMap(TextRewriting.blockTexts)) }
        let cleaner = TextCleaner(options: options, language: base.metadata.language, dictionary: dictionary)
        for (index, node) in nodes.enumerated() {
            if Task.isCancelled { break }
            _ = cleaner.clean(node, tally: &tally)
            progress?(Double(index + 1) / Double(max(nodes.count, 1)))
        }
        return tally
    }

    /// Похоже ли на дореформенную орфографию: проба по первым главам.
    public static func detectsPrereform(_ base: any BookDocument) async -> Bool {
        var sample = ""
        for item in base.spine.prefix(4) {
            if let node = try? await base.content(of: item) { sample += node.plainText }
            if sample.count > 60_000 { break }
        }
        return PrereformOrthography.detect(sample)
    }
}
