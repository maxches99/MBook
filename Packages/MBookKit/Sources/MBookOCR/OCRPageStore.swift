import Foundation

/// Кэш распознанного текста на диске: по хешу файла книги и номеру страницы (ADR-062).
///
///     Caches/MBook/OCR/v1/<хеш книги>/meta.json
///     Caches/MBook/OCR/v1/<хеш книги>/<страница>.json
///
/// Страница — отдельный файл, пишется целиком и сразу: закрыли приложение, система
/// убила процесс — распознанное на месте, работа продолжается с первой страницы без
/// файла. Хеш файла, а не идентификатор записи: та же книга, добавленная заново, или
/// копия на другом устройстве не распознаётся второй раз. Лежит в Caches: пропало —
/// распознаётся заново.
public struct OCRPageStore: Sendable {
    /// Сменилась разметка страниц или способ сборки текста — старый кэш стирается.
    public static let formatVersion = 1

    /// Что известно о книге целиком: сколько страниц без текстового слоя и чем их читали.
    public struct Meta: Codable, Sendable, Equatable {
        /// Страниц, которым нужно распознавание (у остальных есть свой текстовый слой).
        public var pagesNeeded: Int
        public var pageCount: Int
        public var languages: [String]

        public init(pagesNeeded: Int, pageCount: Int, languages: [String]) {
            self.pagesNeeded = pagesNeeded
            self.pageCount = pageCount
            self.languages = languages
        }
    }

    public let root: URL

    public init(root: URL? = nil) {
        self.root = root ?? Self.defaultRoot()
    }

    public static let shared = OCRPageStore()

    public static func defaultRoot() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MBook/OCR")
    }

    private var versionRoot: URL { root.appendingPathComponent("v\(Self.formatVersion)") }

    public func directory(hash: String) -> URL {
        versionRoot.appendingPathComponent(Self.safe(hash))
    }

    /// Хеш — имя папки: лишнее из него не должно вывести за пределы кэша.
    static func safe(_ hash: String) -> String {
        let cleaned = hash.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return cleaned.isEmpty ? "unknown" : String(cleaned.prefix(128))
    }

    // MARK: - Страницы

    public func page(hash: String, index: Int) -> OCRPage? {
        guard let data = try? Data(contentsOf: file(hash: hash, index: index)) else { return nil }
        return try? JSONDecoder().decode(OCRPage.self, from: data)
    }

    public func text(hash: String, index: Int) -> String? {
        page(hash: hash, index: index)?.text
    }

    public func write(_ page: OCRPage, hash: String, index: Int) throws {
        let folder = directory(hash: hash)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(page).write(to: file(hash: hash, index: index), options: .atomic)
    }

    /// Номера страниц, которые уже распознаны.
    public func donePages(hash: String) -> Set<Int> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory(hash: hash).path)) ?? []
        return Set(names.compactMap { name in
            name.hasSuffix(".json") && name != "meta.json" ? Int(name.dropLast(5)) : nil
        })
    }

    public func doneCount(hash: String) -> Int {
        donePages(hash: hash).count
    }

    /// Отпечаток того, что лежит в кэше: число распознанных страниц. Индекс поиска
    /// помнит его вместе с хешем книги и пересобирает книгу, когда он вырос.
    public func stamp(hash: String) -> String {
        let count = doneCount(hash: hash)
        return count == 0 ? "" : "+ocr\(count)"
    }

    // MARK: - Книга целиком

    public func meta(hash: String) -> Meta? {
        guard let data = try? Data(contentsOf: directory(hash: hash).appendingPathComponent("meta.json")) else { return nil }
        return try? JSONDecoder().decode(Meta.self, from: data)
    }

    public func writeMeta(_ meta: Meta, hash: String) throws {
        let folder = directory(hash: hash)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(meta).write(to: folder.appendingPathComponent("meta.json"), options: .atomic)
    }

    public func remove(hash: String) {
        try? FileManager.default.removeItem(at: directory(hash: hash))
    }

    /// Убрать кэш книг, которых на полке больше нет, и кэш старых версий разметки.
    public func prune(keeping hashes: Set<String>) {
        let manager = FileManager.default
        let keep = Set(hashes.map(Self.safe))
        for name in (try? manager.contentsOfDirectory(atPath: root.path)) ?? [] where name != "v\(Self.formatVersion)" {
            try? manager.removeItem(at: root.appendingPathComponent(name))
        }
        for name in (try? manager.contentsOfDirectory(atPath: versionRoot.path)) ?? [] where !keep.contains(name) {
            try? manager.removeItem(at: versionRoot.appendingPathComponent(name))
        }
    }

    /// Сколько места занимает кэш (настройки).
    public func size() -> Int {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total = 0
        for case let url as URL in enumerator {
            total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }

    private func file(hash: String, index: Int) -> URL {
        directory(hash: hash).appendingPathComponent("\(index).json")
    }
}
