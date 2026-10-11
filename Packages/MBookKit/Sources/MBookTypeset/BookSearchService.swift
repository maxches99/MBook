import CoreGraphics
import Foundation
import MBookDomain

/// Поиск по всей книге. Главы разбираются на лету и по одной, результаты отдаются
/// потоком: на толстой книге первые совпадения видны, пока идёт остальное.
public actor BookSearchService {
    public struct Progress: Sendable {
        public let hits: [SearchHit]
        public let scannedChapters: Int
        public let totalChapters: Int
        public let isFinished: Bool
        /// Упёрлись в лимит: совпадений в книге больше, чем показано.
        public let isTruncated: Bool
    }

    private let document: any BookDocument
    private let settings: ReaderSettings
    private var texts: [Int: String] = [:]
    private var order: [Int] = []
    private var cachedLength = 0
    /// Бюджет кэша в символах: текст толстого романа целиком (~12 МБ в UTF-16),
    /// чтобы повторный поиск не разбирал книгу заново.
    private let cacheBudget = 6_000_000

    public init(document: any BookDocument, settings: ReaderSettings) {
        self.document = document
        // Текст для поиска строим без переносов: мягкие дефисы в нём только мешают,
        // а смещения без них — те самые, что понимает `ReadingLocator`.
        var plain = settings
        plain.hyphenation = false
        self.settings = plain
    }

    public func search(_ query: String, limit: Int = 300) -> AsyncStream<Progress> {
        AsyncStream { continuation in
            let task = Task {
                var collected: [SearchHit] = []
                let total = document.spine.count

                for item in document.spine {
                    if Task.isCancelled { break }
                    let text = await plainText(at: item.index)
                    let found = BookSearch.hits(
                        in: text, query: query, spineIndex: item.index, limit: limit - collected.count
                    )
                    collected.append(contentsOf: found)
                    continuation.yield(Progress(
                        hits: collected,
                        scannedChapters: item.index + 1,
                        totalChapters: total,
                        isFinished: collected.count >= limit || item.index == total - 1,
                        isTruncated: collected.count >= limit
                    ))
                    if collected.count >= limit { break }
                    await Task.yield()
                }

                if !Task.isCancelled {
                    continuation.yield(Progress(
                        hits: collected, scannedChapters: total, totalChapters: total,
                        isFinished: true, isTruncated: collected.count >= limit
                    ))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Текст главы без переносов — для параллельного чтения.
    public func chapterText(at index: Int) async -> String {
        await plainText(at: index)
    }

    /// Текст главы и её якоря (`id` элементов) — в смещениях читателя, как у
    /// `ReadingLocator`: по ним фразы озвучки EPUB встают на место в тексте (ADR-078).
    /// Вёрстка та же, что у поиска; текст заодно ложится в кэш.
    public func chapterAnchors(at index: Int) async -> (text: String, anchors: [String: Int]) {
        guard document.spine.indices.contains(index),
              let node = try? await document.content(of: document.spine[index]) else { return ("", [:]) }
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node,
            spineIndex: index,
            columnWidth: 320,
            columnHeight: 520,
            bookLanguage: document.metadata.language,
            textOnly: true
        ))
        return (chapter.plainString, chapter.anchors.mapValues(chapter.plainOffset(for:)))
    }

    /// Имена по всей книге — для вкладки «Имена». Считается один раз.
    public func names() async -> [NameIndex.Entry] {
        if let cachedNames { return cachedNames }
        var chapters: [(spine: Int, text: String)] = []
        for item in document.spine {
            if Task.isCancelled { return [] }
            chapters.append((item.index, await plainText(at: item.index)))
        }
        let names = NameIndex.names(in: chapters)
        cachedNames = names
        return names
    }

    private var cachedNames: [NameIndex.Entry]?

    /// Текст главы в тех же единицах, что и строка вёрстки: искать надо по тому,
    /// что читатель увидит на странице, иначе переход промахнётся.
    func plainText(at index: Int) async -> String {
        if let cached = texts[index] {
            touch(index)
            return cached
        }
        guard document.spine.indices.contains(index),
              let node = try? await document.content(of: document.spine[index])
        else { return "" }

        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node,
            spineIndex: index,
            columnWidth: 320,
            columnHeight: 520,
            bookLanguage: document.metadata.language,
            textOnly: true
        ))
        let text = chapter.attributed.string
        texts[index] = text
        cachedLength += text.utf16.count
        touch(index)
        while cachedLength > cacheBudget, order.count > 1, let oldest = order.first {
            order.removeFirst()
            cachedLength -= texts.removeValue(forKey: oldest)?.utf16.count ?? 0
        }
        return text
    }

    private func touch(_ index: Int) {
        order.removeAll { $0 == index }
        order.append(index)
    }
}
