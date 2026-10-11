@preconcurrency import AVFoundation
import Foundation
import MBookAudio
import MBookDomain
import MBookTypeset
import MBookXML
import Testing
@testable import MBookFormatEPUB
@testable import MBookLibrary
@testable import MBookReader

@Suite("Озвучка EPUB (Media Overlays)", .serialized)
struct MediaOverlayTests {
    // MARK: - Время SMIL

    @Test("Значения времени SMIL: полные, частичные, с единицами, npt=")
    func clockValues() {
        #expect(SMILClock.seconds("1:02:03.5") == 3723.5)
        #expect(SMILClock.seconds("02:03.5") == 123.5)
        #expect(SMILClock.seconds("0:00:01") == 1)
        #expect(SMILClock.seconds("12.3s") == 12.3)
        #expect(SMILClock.seconds("500ms") == 0.5)
        #expect(SMILClock.seconds("1.5min") == 90)
        #expect(SMILClock.seconds("2h") == 7200)
        #expect(SMILClock.seconds("7.25") == 7.25)
        #expect(SMILClock.seconds("npt=12.3s") == 12.3)
        #expect(SMILClock.seconds("npt=0:00:04.200") == 4.2)
        #expect(SMILClock.seconds(" 3s ") == 3)
        #expect(SMILClock.seconds("") == nil)
        #expect(SMILClock.seconds(nil) == nil)
        #expect(SMILClock.seconds("abc") == nil)
        #expect(SMILClock.seconds("1:2:3:4") == nil)
        #expect(SMILClock.seconds("-1s") == nil)
    }

    // MARK: - SMIL

    @Test("SMIL: вложенные seq, пути относительно SMIL, пары без звука пропускаются")
    func smilParsing() {
        let smil = XMLReader.parse("""
        <smil xmlns="http://www.w3.org/ns/SMIL" xmlns:epub="http://www.idpf.org/2007/ops" version="3.0">
          <body>
            <seq id="s1" epub:textref="../text/ch1.xhtml#sec" epub:type="chapter">
              <par id="p1"><text src="../text/ch1.xhtml#w1"/><audio src="../audio/ch1.mp3" clipBegin="0:00:00.000" clipEnd="0:00:01.500"/></par>
              <seq epub:textref="../text/ch1.xhtml#table">
                <par id="p2"><text src="../text/ch1.xhtml#w2"/><audio src="../audio/ch1.mp3" clipBegin="1.5s" clipEnd="3200ms"/></par>
              </seq>
              <par id="p3"><text src="../text/ch1.xhtml#w3"/></par>
              <par id="p4"><text src="../text/ch1.xhtml#caf%C3%A9"/><audio src="../audio/ch1.mp3" clipBegin="npt=3.2s"/></par>
            </seq>
          </body>
        </smil>
        """)
        let entries = SMILParser.entries(in: smil, smilPath: "OEBPS/smil/ch1.smil")
        #expect(entries.map(\.fragment) == ["w1", "w2", "café"])
        #expect(entries.allSatisfy { $0.textPath == "OEBPS/text/ch1.xhtml" && $0.audio == "OEBPS/audio/ch1.mp3" })
        #expect(entries.map(\.begin) == [0, 1.5, 3.2])
        #expect(entries[1].end == 3.2)
        #expect(entries[2].end == nil)
    }

    // MARK: - Сопоставление с текстом

    @Test("Карта: фраза — от своего якоря до следующей или до конца абзаца")
    func mapping() {
        let text = "Раз два. Три четыре.\nПять шесть.\nХвост без озвучки."
        let chapter = MediaOverlaySync.Chapter(text: text, anchors: ["a": 0, "b": 9, "c": 21, "lost": 3])
        let overlay = MediaOverlay(clips: [
            .init(spine: 0, fragment: "a", audio: "a.mp3", begin: 0, end: 1),
            .init(spine: 0, fragment: "b", audio: "a.mp3", begin: 1, end: 2.5),
            .init(spine: 0, fragment: "c", audio: "a.mp3", begin: 2.5, end: 4),
            // Назад по тексту — выбрасывается; якоря нет — тоже.
            .init(spine: 0, fragment: "a", audio: "a.mp3", begin: 4, end: 5),
            .init(spine: 0, fragment: "missing", audio: "a.mp3", begin: 5, end: 6),
            .init(spine: 1, fragment: nil, audio: "b.mp3", begin: 0.5, end: 2),
        ])
        let manifest = MediaOverlaySync.manifest(overlay: overlay, title: "Книга", authors: [], chapterTitles: [0: "Первая"])
        #expect(manifest.tracks.map(\.fileName) == ["a.mp3", "b.mp3"])
        #expect(manifest.tracks.map(\.duration) == [6, 2])
        #expect(manifest.chapters.map(\.title) == ["Первая", "Глава 2"])
        #expect(manifest.chapters.map(\.start) == [0, 6.5])

        let second = MediaOverlaySync.Chapter(text: "Вся глава целиком.", anchors: [:])
        let map = MediaOverlaySync.map(overlay: overlay, manifest: manifest, chapters: [0: chapter, 1: second], bookHash: "h")
        let ns = text as NSString
        #expect(map.sentences.count == 4)
        #expect(ns.substring(with: NSRange(location: map.sentences[0].offset, length: map.sentences[0].length)) == "Раз два.")
        #expect(ns.substring(with: NSRange(location: map.sentences[1].offset, length: map.sentences[1].length)) == "Три четыре.")
        // Последняя фраза абзаца не захватывает следующий абзац.
        #expect(ns.substring(with: NSRange(location: map.sentences[2].offset, length: map.sentences[2].length)) == "Пять шесть.")
        #expect(map.sentences[3].spine == 1 && map.sentences[3].offset == 0 && map.sentences[3].length == 18)
        #expect(map.sentences.map(\.start) == [0, 1, 2.5, 6.5])
        #expect(map.sentenceIndex(at: 1.7) == 1)
        #expect(map.sentenceIndex(at: 6.6) == 3)
        #expect(map.sentenceIndex(spine: 0, offset: 12) == 1)
        #expect(abs(map.coverage - 4.0 / 6.0) < 0.001)
    }

    // MARK: - Книга целиком

    @Test("EPUB: манифест, SMIL, active-class, duration; звук извлекается из ZIP потоком")
    func document() async throws {
        let book = try await Self.makeEPUB()
        defer { try? FileManager.default.removeItem(at: book) }
        let epub = try EPUBDocument(data: try Data(contentsOf: book))
        #expect(epub.hasMediaOverlay)
        #expect(epub.mediaOverlayFiles == [1: "OEBPS/smil/ch1.smil", 2: "OEBPS/smil/ch2.smil"])
        let overlay = try #require(epub.mediaOverlay())
        #expect(overlay.activeClass == "-epub-media-overlay-active")
        #expect(overlay.duration == 4)
        #expect(overlay.clips.map(\.spine) == [1, 1, 1, 2, 2])
        #expect(overlay.clips.map(\.fragment) == ["s1", "s2", "s3", "s4", "s5"])
        #expect(overlay.audioFiles == ["OEBPS/audio/ch1.m4a", "OEBPS/audio/ch2.m4a"])

        // Якоря фраз — и в начале абзаца (`<p><span id>`), и в середине, и у блоков.
        let search = BookSearchService(document: epub, settings: ReaderSettings())
        let first = await search.chapterAnchors(at: 1)
        #expect(first.anchors == ["s1": 0, "s2": 14, "s3": 28])
        #expect(first.text.hasPrefix("Первая фраза. Вторая фраза.\nТретья фраза."))
        #expect(await search.chapterAnchors(at: 2).anchors == ["s4": 0, "s5": 13])

        // Сжатый deflate файл больше куска — извлекается по кускам и совпадает с исходным.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("overlay-extract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = try ZIPArchive(data: try Data(contentsOf: book))
        let big = folder.appendingPathComponent("big.txt")
        try archive.extract("OEBPS/big.txt", to: big)
        #expect(try Data(contentsOf: big) == Self.bigText)
        let audio = folder.appendingPathComponent("ch1.m4a")
        try epub.extractFile("OEBPS/audio/ch1.m4a", to: audio)
        let duration = try await AVURLAsset(url: audio).load(.duration).seconds
        #expect(abs(duration - 2) < 0.2)
        #expect(!FileManager.default.fileExists(atPath: audio.appendingPathExtension("part").path))

        // Книга без озвучки — без значка.
        let plain = try EPUBDocument(data: try EPUBTests.makeEPUB())
        #expect(!plain.hasMediaOverlay)
        #expect(plain.mediaOverlay() == nil)
    }

    @Test("Импорт: значок на полке; «читать и слушать» по озвучке, подсветка, тап, переход главы, место")
    @MainActor
    func listenAlong() async throws {
        let book = try await Self.makeEPUB()
        defer { try? FileManager.default.removeItem(at: book) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("overlay-library-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        guard case .imported(let record) = try await store.importBook(from: book) else {
            Issue.record("не импортировалась")
            return
        }
        #expect(record.hasMediaOverlay == true)
        defer { PaginationCache().removeAll(book: record.contentHash) }

        let document = try await store.open(record)
        let model = ReaderViewModel(record: record, document: document, store: store, settings: ReaderSettings())
        await model.prepare(columnSize: CGSize(width: 320, height: 520))
        await model.reveal(spine: 1, plainOffset: 0)
        let listen = ListenAlongController(model: model)
        #expect(listen.isMediaOverlay)
        #expect(await listen.isAvailable())

        await listen.start()
        let player = try #require(listen.player)
        #expect(listen.isActive)
        #expect(player.manifest.tracks.count == 2)
        #expect(player.chapters.map(\.title) == ["Первая глава", "Вторая глава"])
        // Звук стоит на первой фразе экрана, она подсвечена.
        let chapter = try #require(model.chapter)
        #expect(chapter.typeset.spineIndex == 1)
        let highlight = try #require(model.speechRange)
        #expect(chapter.typeset.plainText(in: highlight.range) == "Первая фраза.")

        // Тап по третьей фразе — перемотка к её началу в звуке.
        let third = try #require(chapter.typeset.anchors["s3"])
        #expect(listen.seek(toTypesetIndex: third + 2))
        #expect(abs(player.currentTime - 1.4) < 0.01)
        #expect(model.speechRange.map { chapter.typeset.plainText(in: $0.range) } == "Третья фраза.")

        // Звук ушёл во второй файл — страница сама переходит во вторую главу.
        listen.pause()
        player.seek(to: 2.7)
        for _ in 0..<100 where model.chapter?.typeset.spineIndex != 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.chapter?.typeset.spineIndex == 2)
        let next = try #require(model.chapter)
        #expect(model.speechRange.map { next.typeset.plainText(in: $0.range) } == "Пятая фраза во второй главе.")

        // Стоп: место — текстовое, на звучавшей фразе; временный звук удалён.
        listen.stop()
        for _ in 0..<100 where (await store.book(id: record.id))?.locator?.spineIndex != 2 { try await Task.sleep(for: .milliseconds(20)) }
        let saved = try #require(await store.book(id: record.id)?.locator)
        #expect(saved.spineIndex == 2)
        #expect(saved.elementID != ReadingLocator.audioMarker)
        #expect(!FileManager.default.fileExists(atPath: MediaOverlayAudio.root.appendingPathComponent(record.contentHash).path))
    }

    // MARK: - Тестовая книга

    static let bigText = Data(String(repeating: "Озвучка EPUB читается из архива по кускам. ", count: 60_000).utf8)

    /// Крошечный EPUB 3 с озвучкой: обложка без озвучки, две главы, SMIL в своей папке,
    /// звук — два сгенерированных M4A по 2 секунды. Упакован штатным zip (deflate).
    static func makeEPUB() async throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("overlay-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for folder in ["META-INF", "OEBPS/text", "OEBPS/smil", "OEBPS/audio"] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        func write(_ contents: String, _ path: String) throws {
            try Data(contents.utf8).write(to: directory.appendingPathComponent(path))
        }
        try write("application/epub+zip", "mimetype")
        try write("""
        <?xml version="1.0"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """, "META-INF/container.xml")
        try write("""
        <?xml version="1.0"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="uid">urn:uuid:overlay-test</dc:identifier>
            <dc:title>Сказка с голосом</dc:title>
            <dc:creator>Анна Сказочница</dc:creator>
            <dc:language>ru</dc:language>
            <meta property="media:duration" refines="#smil1">0:00:02.000</meta>
            <meta property="media:duration" refines="#smil2">0:00:02.000</meta>
            <meta property="media:duration">0:00:04.000</meta>
            <meta property="media:narrator">Синтезатор</meta>
            <meta property="media:active-class">-epub-media-overlay-active</meta>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="cover" href="text/cover.xhtml" media-type="application/xhtml+xml"/>
            <item id="c1" href="text/ch1.xhtml" media-type="application/xhtml+xml" media-overlay="smil1"/>
            <item id="c2" href="text/ch2.xhtml" media-type="application/xhtml+xml" media-overlay="smil2"/>
            <item id="smil1" href="smil/ch1.smil" media-type="application/smil+xml"/>
            <item id="smil2" href="smil/ch2.smil" media-type="application/smil+xml"/>
            <item id="a1" href="audio/ch1.m4a" media-type="audio/mp4"/>
            <item id="a2" href="audio/ch2.m4a" media-type="audio/mp4"/>
            <item id="big" href="big.txt" media-type="text/plain"/>
          </manifest>
          <spine><itemref idref="cover"/><itemref idref="c1"/><itemref idref="c2"/></spine>
        </package>
        """, "OEBPS/content.opf")
        try write("""
        <?xml version="1.0"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <body><nav epub:type="toc"><ol>
          <li><a href="text/cover.xhtml">Обложка</a></li>
          <li><a href="text/ch1.xhtml">Первая глава</a></li>
          <li><a href="text/ch2.xhtml">Вторая глава</a></li>
        </ol></nav></body></html>
        """, "OEBPS/nav.xhtml")
        try write("""
        <?xml version="1.0"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><body><h1>Сказка с голосом</h1></body></html>
        """, "OEBPS/text/cover.xhtml")
        try write("""
        <?xml version="1.0"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><body>
        <p><span id="s1">Первая фраза.</span> <span id="s2">Вторая фраза.</span></p>
        <p><span id="s3">Третья фраза.</span></p>
        </body></html>
        """, "OEBPS/text/ch1.xhtml")
        try write("""
        <?xml version="1.0"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><body>
        <h2 id="s4">Вторая глава</h2>
        <p id="s5">Пятая фраза во второй главе.</p>
        </body></html>
        """, "OEBPS/text/ch2.xhtml")
        try write("""
        <?xml version="1.0" encoding="UTF-8"?>
        <smil xmlns="http://www.w3.org/ns/SMIL" xmlns:epub="http://www.idpf.org/2007/ops" version="3.0">
          <body>
            <seq id="seq1" epub:textref="../text/ch1.xhtml" epub:type="bodymatter chapter">
              <par id="p1"><text src="../text/ch1.xhtml#s1"/><audio src="../audio/ch1.m4a" clipBegin="0:00:00.000" clipEnd="0:00:00.700"/></par>
              <par id="p2"><text src="../text/ch1.xhtml#s2"/><audio src="../audio/ch1.m4a" clipBegin="700ms" clipEnd="1.4s"/></par>
              <par id="p3"><text src="../text/ch1.xhtml#s3"/><audio src="../audio/ch1.m4a" clipBegin="00:01.400" clipEnd="00:02.000"/></par>
            </seq>
          </body>
        </smil>
        """, "OEBPS/smil/ch1.smil")
        try write("""
        <?xml version="1.0" encoding="UTF-8"?>
        <smil xmlns="http://www.w3.org/ns/SMIL" xmlns:epub="http://www.idpf.org/2007/ops" version="3.0">
          <body>
            <par id="p4"><text src="../text/ch2.xhtml#s4"/><audio src="../audio/ch2.m4a" clipBegin="0s" clipEnd="0.6s"/></par>
            <par id="p5"><text src="../text/ch2.xhtml#s5"/><audio src="../audio/ch2.m4a" clipBegin="0.6s" clipEnd="2s"/></par>
          </body>
        </smil>
        """, "OEBPS/smil/ch2.smil")
        try bigText.write(to: directory.appendingPathComponent("OEBPS/big.txt"))
        try tone(directory.appendingPathComponent("OEBPS/audio/ch1.m4a"), seconds: 2, frequency: 440)
        try tone(directory.appendingPathComponent("OEBPS/audio/ch2.m4a"), seconds: 2, frequency: 660)

        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("overlay-\(UUID().uuidString).epub")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = directory
        process.arguments = ["-q", "-X", "-r", archive.path, "mimetype", "META-INF", "OEBPS"]
        try process.run()
        process.waitUntilExit()
        return archive
    }

    /// Тон в AAC: звук нужен настоящий, но речь распознавать не придётся — время в SMIL.
    static func tone(_ url: URL, seconds: Double, frequency: Double) throws {
        let rate = 22050.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
        ])
        let frames = AVAudioFrameCount(seconds * rate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let samples = buffer.floatChannelData![0]
        for index in 0..<Int(frames) {
            samples[index] = Float(0.2 * sin(2 * Double.pi * frequency * Double(index) / rate))
        }
        try file.write(from: buffer)
    }
}
