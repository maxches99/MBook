import AppKit
import CoreGraphics
import MBookFormatEPUB
@testable import MBookMacUI
import SwiftUI
import Foundation
import MBookDomain
import MBookReader
import Testing
@testable import MBookFormats
@testable import MBookLibrary

@Suite("Комиксы: ComicInfo, манга, развороты", .serialized)
struct ComicTests {
    static let comicInfo = """
    <?xml version="1.0" encoding="utf-8"?>
    <ComicInfo xmlns:xsd="http://www.w3.org/2001/XMLSchema">
      <Title>Начало пути</Title>
      <Series>Сага о ветре</Series>
      <Number>3</Number>
      <Writer>Иван Сценаристов, Пётр Соавторов</Writer>
      <Penciller>Анна Художникова, Иван Сценаристов</Penciller>
      <Summary>Герои отправляются &amp; спорят.</Summary>
      <LanguageISO>ja</LanguageISO>
      <Manga>YesAndRightToLeft</Manga>
    </ComicInfo>
    """

    static let pages: [String: Data] = [
        "001.png": ArchiveSamples.png(width: 20, height: 30),
        "002.png": ArchiveSamples.png(width: 20, height: 30),
        "003.png": ArchiveSamples.png(width: 60, height: 30),
    ]

    @Test("ComicInfo.xml → название, серия с номером, авторы, аннотация, язык, справа налево")
    func comicInfo() async throws {
        var files = Self.pages
        files["ComicInfo.xml"] = Data(Self.comicInfo.utf8)
        let data = try FormatsTests.zip(files, name: "manga.cbz")
        let (format, document) = try await FormatsTests.open(data, name: "manga.cbz")
        #expect(format == .cbz)
        let metadata = document.metadata
        #expect(metadata.title == "Начало пути")
        #expect(metadata.series == "Сага о ветре")
        #expect(metadata.seriesIndex == 3)
        #expect(metadata.authors == ["Иван Сценаристов", "Пётр Соавторов", "Анна Художникова"])
        #expect(metadata.annotation == "Герои отправляются & спорят.")
        #expect(metadata.language == "ja")
        #expect(document.pageProgression == .rightToLeft)
        #expect(document.layout == .fixed(pageSize: CGSize(width: 20, height: 30), spread: true))
        #expect(document.spine.count == 3, "ComicInfo.xml — не страница")
        #expect((document as? ComicDocument)?.pageSizes.last == CGSize(width: 60, height: 30))
    }

    @Test("ComicInfo в CB7; без названия выпуска — «Серия #номер»; Manga=Yes — слева направо")
    func comicInfoFallbacks() async throws {
        let xml = "<ComicInfo><Series>Хроники</Series><Number>12a</Number><Manga>Yes</Manga></ComicInfo>"
        let data = try ArchiveSamples.sevenZip([("comicinfo.xml", Data(xml.utf8))] + Self.pages.sorted { $0.key < $1.key })
        let (format, document) = try await FormatsTests.open(data, name: "x.cb7")
        #expect(format == .cb7)
        #expect(document.metadata.title == "Хроники #12a")
        #expect(document.metadata.seriesIndex == 12)
        #expect(document.pageProgression == .leftToRight)
    }

    @Test("На полке: серия из ComicInfo и манга; направление меняется вручную")
    func library() async throws {
        var files = Self.pages
        files["ComicInfo.xml"] = Data(Self.comicInfo.utf8)
        let data = try FormatsTests.zip(files, name: "shelf.cbz")
        let url = FormatsTests.root.appendingPathComponent("Сага 3.cbz")
        try data.write(to: url)
        let store = LibraryStore(root: FormatsTests.root.appendingPathComponent("comics-\(UUID().uuidString)"))
        guard case .imported(let record) = try await store.importBook(from: url) else {
            Issue.record("не импортировался")
            return
        }
        #expect(record.series == "Сага о ветре")
        #expect(record.seriesIndex == 3)
        #expect(record.rightToLeft == true)
        #expect(record.isComic)

        await store.setRightToLeft(bookID: record.id, false)
        #expect(await store.book(id: record.id)?.rightToLeft == false)
        var edited = record
        edited.rightToLeft = true
        try await store.update(edited)
        #expect(await store.book(id: record.id)?.rightToLeft == true)
    }

    @Test("Комикс без ComicInfo: название из имени файла, слева направо, направления в записи нет")
    func plain() async throws {
        let data = try FormatsTests.zip(Self.pages, name: "plain.cbz")
        let (_, document) = try await FormatsTests.open(data, name: "Выпуск 1.cbz")
        #expect(document.metadata.title == "Выпуск 1")
        #expect(document.pageProgression == .leftToRight)
    }

    #if os(macOS)
    /// Сплошная цветная страница 20×30.
    static func page(_ color: CGColor) -> Data {
        let context = CGContext(data: nil, width: 20, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    }

    @Test("Mac: в широком окне разворот, у манги первая страница — справа")
    @MainActor
    func macSpread() async throws {
        let red = CGColor(red: 1, green: 0, blue: 0, alpha: 1)
        let green = CGColor(red: 0, green: 1, blue: 0, alpha: 1)
        let blue = CGColor(red: 0, green: 0, blue: 1, alpha: 1)
        let archive = try ZIPArchive(data: try FormatsTests.zip(
            ["1.png": Self.page(red), "2.png": Self.page(green), "3.png": Self.page(blue)], name: "spread.cbz"))
        let document = try ComicDocument(archive: archive, name: "spread.cbz")
        func render(rightToLeft: Bool) throws -> NSBitmapImageRep {
            var record = BookRecord(title: "Разворот", authors: [], format: .cbz, fileName: "x", fileSize: 0, contentHash: "x",
                                    hasCover: false, locator: ReadingLocator(spineIndex: 1, characterOffset: 0))
            record.rightToLeft = rightToLeft
            let store = LibraryStore(root: FormatsTests.root.appendingPathComponent("mac-\(UUID().uuidString)"))
            let view = NSHostingView(rootView: MacComicView(record: record, document: document, store: store))
            view.frame = CGRect(x: 0, y: 0, width: 1400, height: 900)
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            return bitmap
        }
        func isGreen(_ color: NSColor?) -> Bool { (color?.greenComponent ?? 0) > 0.8 && (color?.blueComponent ?? 1) < 0.2 }
        func isBlue(_ color: NSColor?) -> Bool { (color?.blueComponent ?? 0) > 0.8 && (color?.greenComponent ?? 1) < 0.2 }

        let ltr = try render(rightToLeft: false)
        let scale = CGFloat(ltr.pixelsWide) / 1400
        let y = Int(430 * scale)
        #expect(isGreen(ltr.colorAt(x: Int(500 * scale), y: y)), "слева направо: страница 2 слева")
        #expect(isBlue(ltr.colorAt(x: Int(900 * scale), y: y)), "слева направо: страница 3 справа")

        let rtl = try render(rightToLeft: true)
        #expect(isBlue(rtl.colorAt(x: Int(500 * scale), y: y)), "манга: страница 3 слева")
        #expect(isGreen(rtl.colorAt(x: Int(900 * scale), y: y)), "манга: страница 2 справа")
    }
    #endif

    @Test("Развороты: обложка одна, дальше пары, широкая картинка — одна")
    func spreads() {
        let tall = CGSize(width: 800, height: 1200)
        let wide = CGSize(width: 1600, height: 1200)
        #expect(PageSpreads.screens(sizes: [tall, tall, tall], spread: false) == [[0], [1], [2]])
        #expect(PageSpreads.screens(sizes: [tall, tall, tall, tall, tall], spread: true) == [[0], [1, 2], [3, 4]])
        // 3 — широкая: пара 1–2, затем 3 одна, дальше 4–5 и хвост 6.
        let sizes: [CGSize?] = [tall, tall, tall, wide, tall, tall, tall]
        let screens = PageSpreads.screens(sizes: sizes, spread: true)
        #expect(screens == [[0], [1, 2], [3], [4, 5], [6]])
        // Перед широкой страницей пара неполная.
        #expect(PageSpreads.screens(sizes: [tall, tall, wide, tall], spread: true) == [[0], [1], [2], [3]])
        // Размер неизвестен (EPUB) — обычные пары, как было.
        #expect(PageSpreads.screens(sizes: [nil, nil, nil, nil], spread: true) == [[0], [1, 2], [3]])
        #expect(PageSpreads.screen(containing: 5, in: screens) == 3)
        #expect(PageSpreads.wantsSpread(in: CGSize(width: 1180, height: 820)))
        #expect(!PageSpreads.wantsSpread(in: CGSize(width: 820, height: 1180)))
    }
}
