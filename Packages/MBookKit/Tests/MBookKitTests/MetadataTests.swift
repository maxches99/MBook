import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import MBookLibrary
@testable import MBookSharedUI

@Suite("Правка метаданных")
struct MetadataTests {
    @Test("Своя обложка ставится и убирается, аннотация и язык сохраняются")
    func coverAndFields() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meta-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        guard case .imported(var record) = try await store.importBook(from: CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")) else {
            Issue.record("не импортировалась")
            return
        }
        record.annotation = "Своя аннотация"
        record.language = "en"
        try await store.update(record)
        #expect(await store.book(id: record.id)?.annotation == "Своя аннотация")
        #expect(await store.book(id: record.id)?.language == "en")

        // Картинка 3000×2000 → обложка не больше 1200 по длинной стороне.
        let context = CGContext(data: nil, width: 3000, height: 2000, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
        let png = NSMutableData()
        let destination = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        let cover = try #require(BookMetadataEditor.prepareCover(png as Data))
        let image = try #require(BookMetadataEditor.image(cover))
        #expect(max(image.width, image.height) == 1200)

        try await store.setCover(bookID: record.id, data: cover)
        let withCover = try #require(await store.book(id: record.id))
        #expect(withCover.hasCover)
        #expect(await store.coverData(for: withCover) == cover)

        try await store.setCover(bookID: record.id, data: nil)
        #expect(await store.book(id: record.id)?.hasCover == false)
    }
}
