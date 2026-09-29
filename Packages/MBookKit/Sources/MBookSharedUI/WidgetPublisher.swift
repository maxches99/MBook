import Foundation
import ImageIO
import MBookLibrary
import UniformTypeIdentifiers
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Приложение → виджеты: собрать снимок, положить обложку, попросить систему
/// перерисовать. Зовётся, когда сдвинули место, закрыли книгу, ушли с экрана.
@MainActor
public enum WidgetPublisher {
    public static var goalMinutes: Int {
        get { UserDefaults.standard.object(forKey: "goal.minutes") as? Int ?? 20 }
        set { UserDefaults.standard.set(newValue, forKey: "goal.minutes") }
    }

    public static func publish(_ store: LibraryStore) async {
        // Подборка дня: сегодняшняя и неделя вперёд — для «Цитаты дня» и уведомлений
        // (они нужны и там, где виджетов нет, — на Mac).
        let digest = await QuoteDigestService.refresh(store)
        guard let directory = WidgetSnapshot.directory else { return }
        let books = await store.books()
        let sessions = await store.readingSessions()
        var highlights: [UUID: [Highlight]] = [:]
        for book in books {
            let list = await store.annotations(for: book.id).highlights
            if !list.isEmpty { highlights[book.id] = list }
        }
        var snapshot = WidgetSnapshot.make(books: books, sessions: sessions, highlights: highlights, goalMinutes: goalMinutes)
        var daily: [String: WidgetSnapshot.Quote] = [:]
        for day in digest {
            guard let first = day.items.first else { continue }
            daily[day.key] = WidgetSnapshot.Quote(text: first.highlight.text, note: first.highlight.note, title: first.book.title,
                                                  author: first.book.authorLine, bookID: first.book.id)
        }
        snapshot.daily = daily.isEmpty ? nil : daily
        if let current = snapshot.current, let file = current.coverFile,
           !FileManager.default.fileExists(atPath: directory.appendingPathComponent(file).path),
           let record = books.first(where: { $0.id == current.id }), let data = await store.coverData(for: record) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? thumbnail(data)?.write(to: directory.appendingPathComponent(file))
        }
        guard (try? snapshot.save(to: directory)) == true else { return }
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    /// Виджету хватает обложки в 400 точек: больше — лишняя память у расширения.
    nonisolated static func thumbnail(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(from: source)
    }

    /// То же прямо из файла: ImageIO читает только нужное, без чтения всей обложки в память.
    nonisolated static func thumbnail(at url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return thumbnail(from: source)
    }

    private nonisolated static func thumbnail(from source: CGImageSource) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 400,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
