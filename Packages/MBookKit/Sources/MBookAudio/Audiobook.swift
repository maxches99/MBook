import Foundation
import MBookDomain

/// Глава аудиокниги: откуда начинается и сколько длится — в секундах от начала
/// всей книги. У книги из нескольких файлов глава — это файл.
public struct AudioChapter: Codable, Hashable, Sendable {
    public var title: String
    public var start: Double
    public var duration: Double

    public init(title: String, start: Double, duration: Double) {
        self.title = title
        self.start = start
        self.duration = duration
    }

    public var end: Double { start + duration }
}

/// Файл аудиокниги: имя в папке книги и длительность.
public struct AudioTrack: Codable, Hashable, Sendable {
    public var fileName: String
    public var duration: Double

    public init(fileName: String, duration: Double) {
        self.fileName = fileName
        self.duration = duration
    }
}

/// Всё, что известно об аудиокниге после импорта. Лежит рядом с файлами
/// (`audiobook.json`): открывать книгу, заново разбирая метаданные часового
/// M4B, незачем.
public struct AudiobookManifest: Codable, Hashable, Sendable {
    public var title: String
    public var authors: [String]
    public var narrator: String?
    public var tracks: [AudioTrack]
    public var chapters: [AudioChapter]

    public init(title: String, authors: [String] = [], narrator: String? = nil, tracks: [AudioTrack], chapters: [AudioChapter]) {
        self.title = title
        self.authors = authors
        self.narrator = narrator
        self.tracks = tracks
        self.chapters = chapters
    }

    public var duration: Double { tracks.reduce(0) { $0 + $1.duration } }

    /// Начало каждого файла на общей шкале книги.
    public var trackStarts: [Double] {
        var running = 0.0
        return tracks.map { track in
            defer { running += track.duration }
            return running
        }
    }

    /// Место в книге → файл и время внутри него.
    public func trackPosition(at seconds: Double) -> (track: Int, offset: Double) {
        guard !tracks.isEmpty else { return (0, 0) }
        let time = min(max(seconds, 0), duration)
        let starts = trackStarts
        let index = starts.lastIndex { $0 <= time } ?? 0
        return (index, min(time - starts[index], tracks[index].duration))
    }

    /// Глава, которая звучит в `seconds`.
    public func chapterIndex(at seconds: Double) -> Int {
        guard !chapters.isEmpty else { return 0 }
        return chapters.lastIndex { $0.start <= seconds + 0.01 } ?? 0
    }
}

extension ReadingLocator {
    /// Место в аудиокниге — в тех же полях, что место в тексте: `characterOffset` —
    /// миллисекунды от начала книги, `spineIndex` — глава, `progression` — доля.
    /// Схема библиотеки и синхронизации не меняется (ADR про аудиокниги).
    public static func audio(seconds: Double, duration: Double, chapter: Int = 0) -> ReadingLocator {
        let clamped = max(seconds, 0)
        return ReadingLocator(
            spineIndex: chapter,
            characterOffset: Int((clamped * 1000).rounded()),
            elementID: audioMarker,
            progression: duration > 0 ? min(clamped / duration, 1) : 0
        )
    }

    public static let audioMarker = "audio"

    /// Секунды от начала аудиокниги.
    public var audioSeconds: Double { Double(characterOffset) / 1000 }
}

/// Аудиокнига как документ библиотеки. Текста у неё нет: глав-страниц ноль,
/// поэтому поиск, «Имена» и вёрстка ничего не находят, а читалки выбирают
/// для неё проигрыватель по типу документа.
public struct AudiobookDocument: BookDocument {
    public let manifest: AudiobookManifest
    /// Файлы по порядку — то, что играет проигрыватель.
    public let files: [URL]

    public init(manifest: AudiobookManifest, files: [URL]) {
        self.manifest = manifest
        self.files = files
    }

    public var metadata: BookMetadata { BookMetadata(title: manifest.title, authors: manifest.authors) }
    public var spine: [SpineItem] { [] }
    public var toc: [TOCEntry] { [] }
    public var footnotes: [String: DocumentNode] { [:] }

    public func content(of item: SpineItem) async throws -> DocumentNode {
        throw BookError.unsupportedFormat(String(localized: "аудиокнигу не читают, а слушают"))
    }

    public func resource(_ ref: ResourceRef) async throws -> Data {
        throw BookError.resourceMissing(ref.identifier)
    }
}
