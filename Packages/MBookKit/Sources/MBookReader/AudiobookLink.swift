import Foundation
import MBookAudio
import MBookDomain
import MBookLibrary
import MBookTypeset

/// Книга и её аудиоверсия: «Слушать с этого места» и «Читать с этого места».
/// Если текст сопоставлен с аудиокнигой (`AudioSyncMap`, ADR-049) — точно, по
/// предложению. Иначе грубо, по доле — как у параллельного чтения с переводом
/// (`ParallelMapping`): если глав текста столько же, сколько глав аудио, —
/// та же глава и та же доля в ней; иначе — та же доля всей книги (знаки ↔ секунды).
public enum AudiobookLink {
    /// Место в тексте → секунды аудиокниги. `textSizes` — знаков по главам текста.
    public static func seconds(spine: Int, fraction: Double, textSizes: [Int], chapters: [AudioChapter]) -> Double {
        guard !chapters.isEmpty, !textSizes.isEmpty else { return 0 }
        let target = ParallelMapping.map(spine: spine, fraction: fraction, source: textSizes, target: milliseconds(chapters))
        let chapter = chapters[target.spine]
        return chapter.start + target.fraction * chapter.duration
    }

    /// Секунды аудиокниги → глава текста и доля внутри неё.
    public static func textPosition(seconds: Double, chapters: [AudioChapter], textSizes: [Int]) -> (spine: Int, fraction: Double) {
        guard !chapters.isEmpty, !textSizes.isEmpty else { return (0, 0) }
        let index = chapters.lastIndex { $0.start <= seconds + 0.01 } ?? 0
        let chapter = chapters[index]
        let fraction = chapter.duration > 0 ? (seconds - chapter.start) / chapter.duration : 0
        return ParallelMapping.map(spine: index, fraction: min(max(fraction, 0), 1), source: milliseconds(chapters), target: textSizes)
    }

    private static func milliseconds(_ chapters: [AudioChapter]) -> [Int] {
        chapters.map { max(Int(($0.duration * 1000).rounded()), 1) }
    }

    // MARK: - Переходы

    /// Из читалки в аудиокнигу: записать аудиокниге место, соответствующее
    /// странице, и отдать её запись — её откроют вместо текста.
    @MainActor
    public static func listen(from model: ReaderViewModel) async -> BookRecord? {
        guard let audioID = model.record.audiobookID, let anchor = model.parallelAnchor,
              let audio = await model.store.book(id: audioID),
              let document = try? await model.store.open(audio) as? AudiobookDocument else { return nil }
        let manifest = document.manifest
        var time = seconds(spine: anchor.spine, fraction: anchor.fraction, textSizes: anchor.sizes, chapters: manifest.chapters)
        if let map = await AudioSyncCenter.shared.map(audiobookID: audioID, store: model.store),
           let place = model.handoffLocator, let exact = map.seconds(spine: place.spineIndex, offset: place.characterOffset) {
            time = exact
        }
        await model.saveNow()
        await model.store.updateProgress(
            bookID: audioID, locator: .audio(seconds: time, duration: manifest.duration, chapter: manifest.chapterIndex(at: time))
        )
        return await model.store.book(id: audioID)
    }

    /// Из аудиокниги в текст: записать тексту место по доле и отдать его запись.
    @MainActor
    public static func read(from player: AudiobookPlayer, store: LibraryStore) async -> BookRecord? {
        guard let text = await store.textBook(forAudiobook: player.record.id),
              let document = try? await store.open(text) else { return nil }
        await player.saveNow()
        var locator = await textLocator(seconds: player.currentTime, chapters: player.chapters, document: document)
        if let map = await AudioSyncCenter.shared.map(audiobookID: player.record.id, store: store),
           let exact = textLocator(seconds: player.currentTime, map: map, document: document) {
            locator = exact
        }
        await store.updateProgress(bookID: text.id, locator: locator)
        return await store.book(id: text.id)
    }

    /// Место в тексте по карте синхронизации: начало звучащего предложения.
    public static func textLocator(seconds: Double, map: AudioSyncMap, document: any BookDocument) -> ReadingLocator? {
        guard let index = map.sentenceIndex(at: seconds) else { return nil }
        let sentence = map.sentences[index]
        let sizes = document.spine.map { Double(max($0.characterCount, 1)) }
        guard sizes.indices.contains(sentence.spine) else { return nil }
        let total = sizes.reduce(0, +)
        let before = sizes.prefix(sentence.spine).reduce(0, +)
        // Доля — примерная: вес главы у EPUB до индексации — байты, а не знаки.
        let inChapter = min(Double(sentence.offset) / sizes[sentence.spine], 1)
        let progression = total > 0 ? (before + sizes[sentence.spine] * inChapter) / total : 0
        return ReadingLocator(spineIndex: sentence.spine, characterOffset: sentence.offset, progression: min(max(progression, 0), 1))
    }

    /// Место в тексте по секундам. Знаки в главе — по её настоящему тексту: у EPUB
    /// до индексации «размер главы» — это байты файла, а не знаки.
    public static func textLocator(seconds: Double, chapters: [AudioChapter], document: any BookDocument) async -> ReadingLocator {
        let sizes = document.spine.map(\.characterCount)
        let position = textPosition(seconds: seconds, chapters: chapters, textSizes: sizes)
        let text = await BookSearchService(document: document, settings: ReaderSettings()).chapterText(at: position.spine)
        let offset = Int(Double((text as NSString).length) * position.fraction)
        let weights = sizes.map { Double(max($0, 1)) }
        let total = weights.reduce(0, +)
        let before = weights.prefix(position.spine).reduce(0, +)
        let progression = total > 0 && weights.indices.contains(position.spine)
            ? (before + weights[position.spine] * position.fraction) / total : 0
        return ReadingLocator(spineIndex: position.spine, characterOffset: offset, progression: min(max(progression, 0), 1))
    }
}
