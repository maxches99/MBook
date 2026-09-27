@preconcurrency import AVFoundation
import Foundation
import MBookAudio
import MBookDomain
import Testing
@testable import MBookFormats
@testable import MBookLibrary
@testable import MBookReader

@Suite("Аудиокниги", .serialized)
struct AudiobookTests {
    static let root: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("audiobooks-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Тишина в AAC: M4A на `seconds` секунд, по желанию — с метаданными.
    static func silence(_ name: String, seconds: Double, in folder: URL = root,
                        title: String? = nil, album: String? = nil, artist: String? = nil, composer: String? = nil) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let raw = root.appendingPathComponent("raw-\(UUID().uuidString).m4a")
        let format = AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1)!
        do {
            let file = try AVAudioFile(forWriting: raw, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 22050, AVNumberOfChannelsKey: 1,
            ])
            let frames = AVAudioFrameCount(seconds * 22050)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            try file.write(from: buffer)
        }
        let target = folder.appendingPathComponent(name)
        let tags: [(AVMetadataIdentifier, String?)] = [
            (.commonIdentifierTitle, title), (.commonIdentifierAlbumName, album),
            (.commonIdentifierArtist, artist), (.iTunesMetadataComposer, composer),
        ]
        let metadata = tags.compactMap { identifier, value -> AVMetadataItem? in
            guard let value else { return nil }
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            item.extendedLanguageTag = "und"
            return item
        }
        guard !metadata.isEmpty else {
            try FileManager.default.moveItem(at: raw, to: target)
            return target
        }
        // Метаданные — перепаковкой без перекодирования.
        let session = AVAssetExportSession(asset: AVURLAsset(url: raw), presetName: AVAssetExportPresetPassthrough)!
        session.metadata = metadata
        if #available(macOS 15, iOS 18, *) {
            try await session.export(to: target, as: .m4a)
        } else {
            session.outputURL = target
            session.outputFileType = .m4a
            await session.export()
        }
        return target
    }

    static func store() -> LibraryStore {
        LibraryStore(root: root.appendingPathComponent("library-\(UUID().uuidString)"))
    }

    // MARK: - Импорт

    @Test("Одиночный M4A: запись полки, метаданные, длительность, одна глава, не текст")
    func singleFile() async throws {
        let url = try await Self.silence("book.m4a", seconds: 2, title: "Тихая книга", artist: "Анна Тишина", composer: "Пётр Чтец")
        let store = Self.store()
        guard case .imported(let record) = try await store.importBook(from: url) else {
            Issue.record("не импортировалась")
            return
        }
        #expect(record.format == .audio)
        #expect(record.title == "Тихая книга")
        #expect(record.authors == ["Анна Тишина"])
        #expect(record.narrator == "Пётр Чтец")
        #expect(abs((record.audioDuration ?? 0) - 2) < 0.2)
        #expect(record.fileName == "original.m4a")

        let document = try await store.open(record)
        let audiobook = try #require(document as? AudiobookDocument)
        // Текста нет: поиску, «Именам» и вёрстке нечего разбирать.
        #expect(document.spine.isEmpty)
        #expect(audiobook.manifest.chapters.count == 1)
        #expect(FileManager.default.fileExists(atPath: audiobook.files[0].path))

        // Второй раз — тот же файл, дубль.
        guard case .duplicate = try await store.importBook(from: url) else {
            Issue.record("дубль не узнан")
            return
        }
    }

    @Test("Папка из нескольких файлов — одна книга, файл — глава, порядок естественный")
    func folder() async throws {
        let folder = Self.root.appendingPathComponent("Сказки-\(UUID().uuidString)")
        _ = try await Self.silence("10 Финал.m4a", seconds: 1.5, in: folder)
        _ = try await Self.silence("2 Середина.m4a", seconds: 1, in: folder, title: "Середина", album: "Сказки", artist: "Народ")
        _ = try await Self.silence("1 Начало.m4a", seconds: 1, in: folder, title: "Начало", album: "Сказки", artist: "Народ")
        try Data("не звук".utf8).write(to: folder.appendingPathComponent("readme.txt"))

        #expect(AudiobookSource.isAudiobook(folder))
        let store = Self.store()
        guard case .imported(let record) = try await store.importBook(from: folder) else {
            Issue.record("не импортировалась")
            return
        }
        #expect(record.format == .audio)
        #expect(record.title == "Сказки")
        #expect(record.authors == ["Народ"])
        let audiobook = try #require(try await store.open(record) as? AudiobookDocument)
        let chapters = audiobook.manifest.chapters
        #expect(chapters.map(\.title) == ["Начало", "Середина", "10 Финал"])
        #expect(chapters.count == 3)
        #expect(abs(chapters[1].start - chapters[0].duration) < 0.01)
        #expect(abs(chapters[2].start - chapters[0].duration - chapters[1].duration) < 0.01)
        #expect(abs(audiobook.manifest.duration - 3.5) < 0.3)
        #expect(audiobook.files.count == 3)

        // Шкала книги → файл и время в нём.
        let manifest = audiobook.manifest
        let inThird = manifest.trackPosition(at: chapters[2].start + 0.5)
        #expect(inThird.track == 2)
        #expect(abs(inThird.offset - 0.5) < 0.01)
        #expect(manifest.chapterIndex(at: chapters[1].start + 0.1) == 1)
    }

    @Test("ZIP с теми же файлами — та же книга, что и папка")
    func zipMatchesFolder() async throws {
        let folder = Self.root.appendingPathComponent("zip-\(UUID().uuidString)")
        _ = try await Self.silence("01.m4a", seconds: 1, in: folder, album: "Архив")
        _ = try await Self.silence("02.m4a", seconds: 1, in: folder, album: "Архив")
        let archive = Self.root.appendingPathComponent("book-\(UUID().uuidString).zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = folder
        process.arguments = ["-q", "-X", "-r", archive.path, "01.m4a", "02.m4a"]
        try process.run()
        process.waitUntilExit()

        #expect(try BookFormatDetector.detect(url: archive, data: Data(contentsOf: archive)) == .audio)
        let store = Self.store()
        guard case .imported(let zipped) = try await store.importBook(from: archive) else {
            Issue.record("ZIP не импортировался")
            return
        }
        #expect(zipped.title == "Архив")
        #expect(zipped.fileName == "original.audiobook")
        guard case .duplicate(let same) = try await store.importBook(from: folder) else {
            Issue.record("папка с теми же файлами — не дубль")
            return
        }
        #expect(same.id == zipped.id)
    }

    // MARK: - Текст ↔ аудио

    @Test("Доли: глав поровну — глава в главу, иначе — доля всей книги")
    func mapping() {
        let chapters = [
            AudioChapter(title: "1", start: 0, duration: 100),
            AudioChapter(title: "2", start: 100, duration: 300),
        ]
        // Две главы текста — вторая глава, середина → середина второй главы аудио.
        #expect(abs(AudiobookLink.seconds(spine: 1, fraction: 0.5, textSizes: [1000, 1000], chapters: chapters) - 250) < 0.001)
        let back = AudiobookLink.textPosition(seconds: 250, chapters: chapters, textSizes: [1000, 1000])
        #expect(back.spine == 1)
        #expect(abs(back.fraction - 0.5) < 0.001)

        // Четыре главы текста по 100 знаков: середина третьей — 62,5% книги → 250 с.
        #expect(abs(AudiobookLink.seconds(spine: 2, fraction: 0.5, textSizes: [100, 100, 100, 100], chapters: chapters) - 250) < 0.001)
        // И обратно: 250 с из 400 — 62,5% текста, середина третьей главы.
        let global = AudiobookLink.textPosition(seconds: 250, chapters: chapters, textSizes: [100, 100, 100, 100])
        #expect(global.spine == 2)
        #expect(abs(global.fraction - 0.5) < 0.001)

        // Края не выходят за книгу.
        #expect(AudiobookLink.seconds(spine: 0, fraction: -1, textSizes: [10], chapters: chapters) == 0)
        #expect(AudiobookLink.textPosition(seconds: 10_000, chapters: chapters, textSizes: [10, 10]).spine == 1)
    }

    @Test("Место в тексте по секундам: знаки главы — по её тексту")
    func textLocator() async throws {
        let source = "Глава 1\n\n" + String(repeating: "а", count: 200) + "\n\nГлава 2\n\n" + String(repeating: "б", count: 200)
        let document = try await BookOpener.open(data: Data(source.utf8), format: .txt, name: "Текст.txt").0
        #expect(document.spine.count == 2)
        let chapters = [AudioChapter(title: "1", start: 0, duration: 60), AudioChapter(title: "2", start: 60, duration: 60)]
        let locator = await AudiobookLink.textLocator(seconds: 90, chapters: chapters, document: document)
        #expect(locator.spineIndex == 1)
        let length = document.spine[1].characterCount
        #expect(abs(locator.characterOffset - length / 2) <= 5)
        #expect(abs(locator.progression - 0.75) < 0.05)
    }

    // MARK: - Место и связь

    @Test("Позиция аудио — в ReadingLocator: миллисекунды, глава, доля")
    func locator() throws {
        let locator = ReadingLocator.audio(seconds: 125.25, duration: 500, chapter: 3)
        #expect(locator.characterOffset == 125_250)
        #expect(locator.spineIndex == 3)
        #expect(abs(locator.audioSeconds - 125.25) < 0.0001)
        #expect(abs(locator.progression - 0.2505) < 0.0001)
        // Та же схема JSON, что у места в тексте: синхронизации менять нечего.
        let data = try JSONEncoder().encode(locator)
        #expect(try JSONDecoder().decode(ReadingLocator.self, from: data) == locator)
    }

    @Test("Проигрыватель: начинает с сохранённого места и сохраняет новое")
    @MainActor
    func playerPosition() async throws {
        let folder = Self.root.appendingPathComponent("player-\(UUID().uuidString)")
        _ = try await Self.silence("1.m4a", seconds: 2, in: folder)
        _ = try await Self.silence("2.m4a", seconds: 2, in: folder)
        let store = Self.store()
        guard case .imported(let record) = try await store.importBook(from: folder) else {
            Issue.record("не импортировалась")
            return
        }
        let document = try #require(try await store.open(record) as? AudiobookDocument)
        await store.updateProgress(bookID: record.id, locator: .audio(seconds: 2.5, duration: document.manifest.duration))
        let saved = try #require(await store.book(id: record.id))

        let player = AudiobookPlayer(record: saved, document: document, store: store)
        #expect(abs(player.currentTime - 2.5) < 0.01)
        #expect(player.chapterIndex == 1)
        player.go(toChapter: 0)
        player.skip(by: 1)
        #expect(abs(player.currentTime - 1) < 0.01)
        await player.saveNow()
        let after = try #require(await store.book(id: record.id))
        #expect(abs((after.locator?.audioSeconds ?? -1) - 1) < 0.01)
        #expect(after.locator?.elementID == ReadingLocator.audioMarker)
        player.close()
    }

    @Test("Книга и аудиокнига: связь в одну сторону, у аудио — одна книга")
    func link() async throws {
        let store = Self.store()
        let text = try await FormatsTestsHelper.importText(store, name: "Повесть.txt")
        let other = try await FormatsTestsHelper.importText(store, name: "Другая.txt")
        let url = try await Self.silence("link.m4a", seconds: 1)
        guard case .imported(let audio) = try await store.importBook(from: url) else {
            Issue.record("не импортировалась")
            return
        }
        await store.linkAudiobook(bookID: text.id, audiobookID: audio.id)
        #expect(await store.book(id: text.id)?.audiobookID == audio.id)
        #expect(await store.textBook(forAudiobook: audio.id)?.id == text.id)
        // Та же аудиокнига у другой книги — прежняя связь снимается.
        await store.linkAudiobook(bookID: other.id, audiobookID: audio.id)
        #expect(await store.book(id: text.id)?.audiobookID == nil)
        #expect(await store.textBook(forAudiobook: audio.id)?.id == other.id)
        await store.linkAudiobook(bookID: other.id, audiobookID: nil)
        #expect(await store.textBook(forAudiobook: audio.id) == nil)
    }
}

enum FormatsTestsHelper {
    static func importText(_ store: LibraryStore, name: String) async throws -> BookRecord {
        let url = AudiobookTests.root.appendingPathComponent("\(UUID().uuidString)-\(name)")
        try Data("Глава 1\n\nТекст \(name) \(UUID().uuidString).".utf8).write(to: url)
        guard case .imported(let record) = try await store.importBook(from: url) else { throw BookError.corrupted(name) }
        return record
    }
}
