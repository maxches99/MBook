import CoreGraphics
import Foundation
import MBookDomain
import MBookFormats

/// Производный слой текста книги (ADR-109): PDF «вашей вёрсткой» и «Исправить текст».
/// Файл книги не меняется; настройки — `Books/<id>/textlayer.json`, отпечаток действующих —
/// `BookRecord.textLayer` (в нём сохранены места) и часть `layoutKey`.
public struct TextLayerSettings: Codable, Equatable, Sendable {
    public static let fileName = "textlayer.json"

    /// PDF своей вёрсткой вместо страниц.
    public var reflow = false
    /// Сколько страниц скана было распознано, когда собирали вёрстку: распознали больше —
    /// это другая книга, её собирают заново по кнопке.
    public var reflowStamp = 0
    public var cleanup = TextCleanupOptions()
    public var updatedAt = Date()

    public init(reflow: Bool = false, reflowStamp: Int = 0, cleanup: TextCleanupOptions = TextCleanupOptions()) {
        self.reflow = reflow
        self.reflowStamp = reflowStamp
        self.cleanup = cleanup
    }

    /// nil — текст как в файле.
    public var fingerprint: String? {
        var parts: [String] = []
        if reflow { parts.append("r\(ReflowBook.version).\(reflowStamp)") }
        if !cleanup.isEmpty { parts.append(cleanup.fingerprint) }
        return parts.isEmpty ? nil : parts.joined(separator: "-")
    }

    public static func load(from url: URL) -> TextLayerSettings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(TextLayerSettings.self, from: data)
    }

    public static func load(nextTo bookFile: URL) -> TextLayerSettings? {
        load(from: bookFile.deletingLastPathComponent().appendingPathComponent(fileName))
    }

    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}

/// Распознанный текст сканов (ADR-062) для вёрстки PDF. Модуль OCR стоит над библиотекой,
/// поэтому он сам подключает сюда свой кэш (`OCRReflow.register()`).
public final class ScanTextHook: @unchecked Sendable {
    public static let shared = ScanTextHook()

    public typealias PageProvider = @Sendable (_ hash: String, _ index: Int, _ size: CGSize) -> ReflowPage?
    public typealias TextProvider = @Sendable (_ hash: String, _ index: Int) -> String?
    public typealias CountProvider = @Sendable (_ hash: String) -> Int

    private let lock = NSLock()
    private var pageProvider: PageProvider?
    private var textProvider: TextProvider?
    private var countProvider: CountProvider?

    public func register(page: @escaping PageProvider, text: @escaping TextProvider, count: @escaping CountProvider) {
        lock.withLock {
            pageProvider = page
            textProvider = text
            countProvider = count
        }
    }

    public func page(hash: String, index: Int, size: CGSize) -> ReflowPage? {
        lock.withLock { pageProvider }?(hash, index, size)
    }

    public func text(hash: String, index: Int) -> String? {
        lock.withLock { textProvider }?(hash, index)
    }

    public func recognized(hash: String) -> Int {
        lock.withLock { countProvider }?(hash) ?? 0
    }
}

/// Собранная вёрстка PDF на диске: `Caches/MBook/Reflow/v<версия>/<хеш>-<распознано>.json`.
/// Расходный кэш: стёрли — соберётся заново при открытии.
public enum ReflowCache {
    static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MBook/Reflow/v\(ReflowBook.version)", isDirectory: true)
    }

    static func url(hash: String, stamp: Int) -> URL {
        let safe = hash.filter { $0.isLetter || $0.isNumber }.prefix(128)
        return root.appendingPathComponent("\(safe)-\(stamp).json")
    }

    public static func load(hash: String, stamp: Int) -> ReflowBook? {
        guard let data = try? Data(contentsOf: url(hash: hash, stamp: stamp)),
              let book = try? JSONDecoder().decode(ReflowBook.self, from: data), book.version == ReflowBook.version else { return nil }
        return book
    }

    public static func save(_ book: ReflowBook, hash: String, stamp: Int) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? JSONEncoder().encode(book).write(to: url(hash: hash, stamp: stamp), options: .atomic)
    }

    /// Вёрстка из кэша или собранная заново (и положенная в кэш).
    public static func book(for pdf: PDFBookDocument, hash: String, stamp: Int,
                            progress: (@Sendable (Double) -> Void)? = nil) throws -> ReflowBook {
        if let cached = load(hash: hash, stamp: stamp) { return cached }
        let book = try PDFReflowDocument.build(data: pdf.data, scanPage: { index, size in
            ScanTextHook.shared.page(hash: hash, index: index, size: size)
        }, progress: progress)
        save(book, hash: hash, stamp: stamp)
        return book
    }

    public static func removeAll() {
        try? FileManager.default.removeItem(at: root)
    }
}

public enum TextLayer {
    /// Можно ли исправлять текст: книги с текстом, кроме аудио, комиксов, DjVu и EPUB
    /// с озвучкой (фразы озвучки держатся за смещения в главах файла, ADR-078).
    public static func supports(_ record: BookRecord) -> Bool {
        !(record.format.isAudio || record.isComic || record.format == .djvu || record.hasMediaOverlay == true)
    }

    /// Документ файла → документ слоя. Порядок: вёрстка PDF, затем чистка текста;
    /// разметка глав (ADR-085) ложится уже поверх.
    public static func apply(_ base: any BookDocument, settings: TextLayerSettings, hash: String) async -> any BookDocument {
        var document = base
        if settings.reflow, let pdf = base as? PDFBookDocument,
           let book = try? ReflowCache.book(for: pdf, hash: hash, stamp: settings.reflowStamp) {
            document = PDFReflowDocument(book: book, data: pdf.data, metadata: pdf.metadata)
        }
        return await CleanedDocument.open(base: document, options: settings.cleanup)
    }

    /// Для тех, кто открывает файл книги сам (индекс поиска по библиотеке): слой — только
    /// если места книги сохранены в нём.
    public static func apply(_ base: any BookDocument, record: BookRecord, nextTo fileURL: URL) async -> any BookDocument {
        guard let layer = record.textLayer, let settings = TextLayerSettings.load(nextTo: fileURL),
              settings.fingerprint == layer else { return base }
        return await apply(base, settings: settings, hash: record.contentHash)
    }
}
