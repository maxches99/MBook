import CLibArchive
import Foundation
import MBookDomain
import MBookFormatEPUB

/// Архив с файлами — всё равно какой. ZIP читает свой ридер (он же у EPUB),
/// RAR 4 и 5, 7z и tar — системный libarchive. Комиксы (CBZ/CBR/CB7/CBT) и
/// «архив с одной книгой внутри» идут через этот тип одним путём.
public protocol FileArchive: Sendable {
    /// Файлы архива без папок — пути как в архиве, разделитель «/».
    var fileNames: [String] { get }
    /// Размер файла в распакованном виде.
    func size(of name: String) -> Int?
    func data(for name: String) throws -> Data
}

extension ZIPArchive: FileArchive {
    public var fileNames: [String] { Array(entries.keys) }
}

public enum ArchiveKind: Sendable, Equatable {
    case zip, rar, sevenZip, tar

    /// Вид архива по сигнатуре; nil — не архив (или архив, которого не знаем).
    public static func detect(_ data: Data) -> ArchiveKind? {
        let head = [UInt8](data.prefix(265))
        if head.starts(with: [0x50, 0x4B]) { return .zip }
        // «Rar!␚␇» и дальше 00 (RAR 4) или 01 00 (RAR 5).
        if head.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return .rar }
        if head.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return .sevenZip }
        // tar: «ustar» по смещению 257 (POSIX и GNU; древний v7 без подписи не узнаём).
        if head.count >= 262, head[257..<262].elementsEqual("ustar".utf8) { return .tar }
        return nil
    }
}

public enum FileArchives {
    /// Открыть архив любого известного вида. `extracting` — какие файлы RAR/7z/tar
    /// распаковать сразу (их читают только подряд); ZIP читает любой файл по запросу.
    public static func open(_ data: Data, extracting wanted: (String) -> Bool = { _ in true }) throws -> any FileArchive {
        switch ArchiveKind.detect(data) {
        case .zip: return try ZIPArchive(data: data)
        case .rar, .sevenZip, .tar: return try PackedArchive(data: data, extracting: wanted)
        case nil: throw BookError.unsupportedFormat(String(localized: "неизвестный архив"))
        }
    }

    /// Служебное, что архиваторы кладут рядом с содержимым: ресурсы Finder
    /// (`__MACOSX/`, `._имя`), `.DS_Store`, `Thumbs.db`, `desktop.ini`.
    public static func isJunk(_ name: String) -> Bool {
        let components = name.split(separator: "/")
        if components.contains(where: { $0 == "__MACOSX" || $0.hasPrefix(".") }) { return true }
        let file = components.last.map { $0.lowercased() } ?? ""
        return file == "thumbs.db" || file == "desktop.ini"
    }
}

/// RAR, 7z и tar через libarchive. Эти форматы читаются только подряд (у «сплошных»
/// RAR и 7z иначе нельзя), поэтому нужные файлы распаковываются сразу. Первые несколько
/// мегабайт остаются в памяти, остальное уходит во временную папку и читается оттуда
/// отображением (ADR-068): CBR на 500 МБ не должен занимать 500 МБ оперативной памяти.
/// Остальные файлы архива только перечисляются.
public struct PackedArchive: FileArchive {
    public let fileNames: [String]
    private let sizes: [String: Int]
    private let files: [String: Data]
    private let spool: ArchiveSpool?

    /// Сколько распакованного держать в памяти; дальше — на диск.
    public static let memoryBudget = 16 << 20

    /// Больше — не книга, а архивная бомба или не то, что стоит держать в памяти.
    static let sizeLimit = 1 << 30

    public init(data: Data, extracting wanted: (String) -> Bool = { _ in true }, memoryBudget: Int = PackedArchive.memoryBudget) throws {
        guard let archive = archive_read_new() else { throw BookError.corrupted(String(localized: "архив не открывается")) }
        defer { archive_read_free(archive) }
        archive_read_support_filter_all(archive)
        archive_read_support_format_rar(archive)
        archive_read_support_format_rar5(archive)
        archive_read_support_format_7zip(archive)
        archive_read_support_format_tar(archive)

        var names: [String] = []
        var sizes: [String: Int] = [:]
        var files: [String: Data] = [:]
        var resident = 0
        var spool: ArchiveSpool?
        try data.withUnsafeBytes { buffer in
            guard archive_read_open_memory(archive, buffer.baseAddress, buffer.count) == ARCHIVE_OK else {
                throw Self.failure(archive)
            }
            var total = 0
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                var entry: OpaquePointer?
                let status = archive_read_next_header(archive, &entry)
                if status == ARCHIVE_EOF { break }
                guard status == ARCHIVE_OK || status == ARCHIVE_WARN, let entry else { throw Self.failure(archive) }
                guard Int32(archive_entry_filetype(entry)) == AE_IFREG,
                      let raw = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry) else { continue }
                var name = String(cString: raw).replacingOccurrences(of: "\\", with: "/")
                if name.hasPrefix("./") { name.removeFirst(2) }
                names.append(name)
                sizes[name] = Int(archive_entry_size(entry))
                guard wanted(name) else { continue }
                if archive_entry_is_encrypted(entry) != 0 {
                    throw BookError.unsupportedFormat(String(localized: "архив защищён паролем"))
                }
                var file = Data()
                while true {
                    let count = archive_read_data(archive, &chunk, chunk.count)
                    if count == 0 { break }
                    guard count > 0 else { throw Self.failure(archive) }
                    file.append(chunk, count: count)
                    total += count
                    guard total <= Self.sizeLimit else {
                        throw BookError.corrupted(String(localized: "архив распаковывается больше чем в гигабайт"))
                    }
                }
                if resident + file.count <= memoryBudget {
                    files[name] = file
                    resident += file.count
                } else {
                    let target = spool ?? ArchiveSpool()
                    spool = target
                    try target.store(file, as: name)
                }
            }
        }
        guard !names.isEmpty else { throw BookError.corrupted(String(localized: "в архиве нет файлов")) }
        fileNames = names
        self.sizes = sizes
        self.files = files
        self.spool = spool
    }

    public func size(of name: String) -> Int? { sizes[name] }

    /// Сколько файлов ушло на диск (для проверки).
    var spilledCount: Int { spool?.count ?? 0 }

    public func data(for name: String) throws -> Data {
        if let data = files[name] { return data }
        if let data = spool?.data(for: name) { return data }
        throw BookError.resourceMissing(name)
    }

    private static func failure(_ archive: OpaquePointer) -> BookError {
        let message = archive_error_string(archive).map { String(cString: $0) } ?? String(localized: "архив не читается")
        return BookError.corrupted(message)
    }
}

/// Распакованные файлы архива на диске: во временной папке, пока жив архив. Читаются
/// отображением в память, так что резидентными бывают только открытые страницы.
final class ArchiveSpool: @unchecked Sendable {
    private let directory: URL
    private let lock = NSLock()
    private var urls: [String: URL] = [:]

    init() {
        _ = Self.sweep
        directory = Self.parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return urls.count
    }

    func store(_ data: Data, as name: String) throws {
        lock.lock()
        let url = directory.appendingPathComponent(String(urls.count))
        lock.unlock()
        try data.write(to: url)
        lock.lock()
        urls[name] = url
        lock.unlock()
    }

    func data(for name: String) -> Data? {
        lock.lock()
        let url = urls[name]
        lock.unlock()
        return url.flatMap { try? Data(contentsOf: $0, options: .alwaysMapped) }
    }

    /// Одна общая папка во временной: чистить её проще, чем искать свои папки среди чужих файлов.
    private static let parent = FileManager.default.temporaryDirectory.appendingPathComponent("mbook-archives", isDirectory: true)

    /// Папки, оставшиеся от прошлых запусков, которые закрылись не по-хорошему, — старше суток.
    /// Один раз за процесс: `static let` инициализируется ровно один раз и потокобезопасно.
    private static let sweep: Void = {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for url in entries {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(modified) > 24 * 3600 { try? fm.removeItem(at: url) }
        }
    }()
}
