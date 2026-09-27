import Foundation
import MBookAudio
import MBookDomain
import MBookLibrary
import MBookTypeset

/// Книга и её аудиоверсия: «Слушать с этого места» и «Читать с этого места».
/// Сопоставление грубое, по доле — как у параллельного чтения с переводом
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
        let time = seconds(spine: anchor.spine, fraction: anchor.fraction, textSizes: anchor.sizes, chapters: manifest.chapters)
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
        let locator = await textLocator(seconds: player.currentTime, chapters: player.chapters, document: document)
        await store.updateProgress(bookID: text.id, locator: locator)
        return await store.book(id: text.id)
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
