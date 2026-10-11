import Foundation
import MBookAudio
import MBookDomain
import MBookFormatEPUB

/// Озвучка EPUB (ADR-078) в тех же единицах, что «Читать и слушать» с аудиокнигой
/// (ADR-049): дорожки проигрывателя (`AudiobookManifest`) и карта «фраза текста ↔
/// время» (`AudioSyncMap`). Дальше работает та же машинерия — подсветка, листание за
/// звуком, тап по фразе, экран блокировки. Чистые функции, без файлов и звука.
public enum MediaOverlaySync {
    /// Глава, сверстанная для сопоставления: текст читателя и якоря `id` → смещение.
    public struct Chapter: Sendable {
        public var text: String
        public var anchors: [String: Int]

        public init(text: String, anchors: [String: Int]) {
            self.text = text
            self.anchors = anchors
        }
    }

    /// Дорожки — аудиофайлы в порядке первого звучания; главы проигрывателя — главы
    /// текста с озвучкой, с названиями из оглавления. Длительность дорожки — из SMIL
    /// (`durations` — точная, если файл уже измерен).
    public static func manifest(
        overlay: MediaOverlay,
        title: String,
        authors: [String],
        chapterTitles: [Int: String] = [:],
        durations: [String: Double] = [:]
    ) -> AudiobookManifest {
        let files = overlay.audioFiles
        let tracks = files.map { AudioTrack(fileName: $0, duration: durations[$0] ?? overlay.knownDuration(of: $0)) }
        var starts: [String: Double] = [:]
        var running = 0.0
        for track in tracks {
            starts[track.fileName] = running
            running += track.duration
        }
        // Глава звучит с первой своей фразы и до начала следующей главы.
        var chapters: [AudioChapter] = []
        var seen = Set<Int>()
        for clip in overlay.clips where seen.insert(clip.spine).inserted {
            let start = (starts[clip.audio] ?? 0) + clip.begin
            if let last = chapters.last, start <= last.start { continue }
            if let last = chapters.indices.last { chapters[last].duration = start - chapters[last].start }
            let title = chapterTitles[clip.spine] ?? String(localized: "Глава \(clip.spine + 1)")
            chapters.append(AudioChapter(title: title, start: start, duration: max(running - start, 0)))
        }
        return AudiobookManifest(title: title, authors: authors, tracks: tracks, chapters: chapters)
    }

    /// Карта фраз. Фраза встаёт на якорь своего `id` в главе; кончается там, где
    /// начинается следующая фраза той же главы, но не дальше конца абзаца — якорь
    /// отмечает только начало элемента. Фраза без `id` в ссылке — вся глава.
    ///
    /// Карта требует, чтобы и текст, и время шли вперёд. Фраза, которая назад по
    /// тексту (врезка, прочитанная позже) или назад по времени (файл звучит снова),
    /// выбрасывается: её место в звуке подсветит предыдущая фраза. Нет якоря (`id`
    /// потерялся при разборе) — тоже.
    public static func map(
        overlay: MediaOverlay,
        manifest: AudiobookManifest,
        chapters: [Int: Chapter],
        bookHash: String,
        language: String? = nil,
        textSpine: Int? = nil
    ) -> AudioSyncMap {
        let starts = Dictionary(zip(manifest.tracks.map(\.fileName), manifest.trackStarts), uniquingKeysWith: { first, _ in first })
        struct Placed {
            var clip: MediaOverlay.Clip
            var offset: Int
            var start: Double
            var end: Double
        }
        var placed: [Placed] = []
        for clip in overlay.clips {
            guard let chapter = chapters[clip.spine], let trackStart = starts[clip.audio] else { continue }
            let offset: Int
            if let fragment = clip.fragment {
                guard let anchor = chapter.anchors[fragment] else { continue }
                offset = anchor
            } else {
                offset = 0
            }
            let start = trackStart + clip.begin
            let end = trackStart + (clip.end ?? overlay.knownDuration(of: clip.audio))
            if let last = placed.last {
                if last.clip.spine == clip.spine, offset <= last.offset { continue }
                if start < last.start { continue }
            }
            placed.append(Placed(clip: clip, offset: offset, start: start, end: max(end, start)))
        }

        var sentences: [AudioSyncMap.Sentence] = []
        for (index, item) in placed.enumerated() {
            guard let chapter = chapters[item.clip.spine] else { continue }
            let text = chapter.text as NSString
            var limit = text.length
            if item.clip.fragment != nil {
                limit = paragraphEnd(in: text, from: item.offset)
                if index + 1 < placed.count, placed[index + 1].clip.spine == item.clip.spine {
                    limit = min(limit, placed[index + 1].offset)
                }
            }
            let start = skipBlanks(in: text, from: item.offset, limit: limit)
            let end = trimTrailing(in: text, from: start, to: limit)
            sentences.append(AudioSyncMap.Sentence(
                spine: item.clip.spine, offset: start, length: max(end - start, 1), start: item.start, end: item.end
            ))
        }
        return AudioSyncMap(
            textHash: bookHash,
            audioHash: bookHash,
            locale: language ?? "",
            coverage: overlay.clips.isEmpty ? 0 : Double(sentences.count) / Double(overlay.clips.count),
            sentences: sentences,
            textSpine: textSpine
        )
    }

    /// Конец абзаца: перевод строки после `offset` (сам перевод строки — не текст фразы).
    static func paragraphEnd(in text: NSString, from offset: Int) -> Int {
        guard offset < text.length else { return text.length }
        let found = text.rangeOfCharacter(from: paragraphBreaks, options: [], range: NSRange(location: offset, length: text.length - offset))
        return found.location == NSNotFound ? text.length : found.location
    }

    private static let paragraphBreaks = CharacterSet(charactersIn: "\n\u{2029}")

    private static func skipBlanks(in text: NSString, from offset: Int, limit: Int) -> Int {
        var index = min(max(offset, 0), text.length)
        while index < limit, let scalar = UnicodeScalar(text.character(at: index)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) {
            index += 1
        }
        return index < limit ? index : min(max(offset, 0), text.length)
    }

    private static func trimTrailing(in text: NSString, from start: Int, to limit: Int) -> Int {
        var end = min(limit, text.length)
        while end > start, let scalar = UnicodeScalar(text.character(at: end - 1)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) {
            end -= 1
        }
        return end
    }
}
