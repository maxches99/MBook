import CLibArchive
import Foundation

/// Какие файлы — словарь, и распаковка словарей из архивов.
public enum DictionaryFiles {
    public enum Part: Sendable, Equatable {
        case ifo, idx, idxGz, dict, dictDz, syn, synDz, dsl, dslDz
    }

    /// Часть словаря по имени файла; nil — не часть словаря (может быть архивом).
    public static func part(of name: String) -> Part? {
        let lower = name.lowercased()
        if lower.hasSuffix(".ifo") { return .ifo }
        if lower.hasSuffix(".idx") { return .idx }
        if lower.hasSuffix(".idx.gz") || lower.hasSuffix(".idx.dz") { return .idxGz }
        if lower.hasSuffix(".dict") { return .dict }
        if lower.hasSuffix(".dict.dz") || lower.hasSuffix(".dict.gz") { return .dictDz }
        if lower.hasSuffix(".syn") { return .syn }
        if lower.hasSuffix(".syn.dz") || lower.hasSuffix(".syn.gz") { return .synDz }
        if lower.hasSuffix(".dsl") { return .dsl }
        if lower.hasSuffix(".dsl.dz") || lower.hasSuffix(".dsl.gz") { return .dslDz }
        return nil
    }

    /// Имя без расширений части: «Mueller7.dict.dz» → «Mueller7».
    static func baseName(_ name: String) -> String {
        let suffixes = [".idx.gz", ".idx.dz", ".dict.dz", ".dict.gz", ".syn.dz", ".syn.gz", ".dsl.dz", ".dsl.gz",
                        ".ifo", ".idx", ".dict", ".syn", ".dsl"]
        let lower = name.lowercased()
        for suffix in suffixes where lower.hasSuffix(suffix) { return String(name.dropLast(suffix.count)) }
        return name
    }

    /// Таблица сокращений Lingvo (`…_abrv.dsl`) — не словарь, а расшифровка помет.
    static func isAbbreviations(_ name: String) -> Bool {
        baseName((name as NSString).lastPathComponent).lowercased().hasSuffix("_abrv")
    }

    static let archiveExtensions: Set<String> = ["zip", "tar", "tgz", "gz", "bz2", "tbz", "tbz2", "xz", "txz", "7z", "rar"]

    /// Архив, в котором может лежать словарь (`.tar.gz`, `.zip`, `.7z`…). `.idx.gz`
    /// и `.dsl.dz` — не архивы, а сжатые части.
    public static func isArchive(_ url: URL) -> Bool {
        part(of: url.lastPathComponent) == nil && archiveExtensions.contains(url.pathExtension.lowercased())
    }

    /// Файл словаря: часть по имени или архив, в котором есть `.ifo` или `.dsl`.
    /// Архив открывается только ради списка имён: FB2 в ZIP — книга, не словарь.
    public static func isDictionaryFile(_ url: URL) -> Bool {
        if part(of: url.lastPathComponent) != nil { return true }
        guard isArchive(url) else { return false }
        let names = (try? archiveNames(url)) ?? []
        return names.contains { name in
            guard let part = part(of: name), !FileArchiveJunk.isJunk(name) else { return false }
            return part == .ifo || part == .dsl || part == .dslDz
        }
    }

    // MARK: - Архивы

    /// Имена файлов в архиве — без распаковки содержимого (кроме сжатых потоком
    /// tar.gz, где пройти до конца можно только распаковав).
    static func archiveNames(_ url: URL) throws -> [String] {
        var names: [String] = []
        try withArchive(url) { archive in
            while true {
                var entry: OpaquePointer?
                let status = archive_read_next_header(archive, &entry)
                if status == ARCHIVE_EOF { break }
                guard status == ARCHIVE_OK || status == ARCHIVE_WARN, let entry else { throw failure(archive) }
                if Int32(archive_entry_filetype(entry)) == AE_IFREG,
                   let raw = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry) {
                    names.append(String(cString: raw))
                }
                archive_read_data_skip(archive)
            }
        }
        return names
    }

    /// Распаковать части словарей из архива в папку (пути внутри сохраняются,
    /// «..» и абсолютные — нет). Распаковка потоком, кусками.
    static func extract(_ url: URL, to directory: URL, limit: Int64 = 4 << 30) throws -> [URL] {
        var result: [URL] = []
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try withArchive(url) { archive in
            var total: Int64 = 0
            var buffer = [UInt8](repeating: 0, count: 256 * 1024)
            while true {
                var entry: OpaquePointer?
                let status = archive_read_next_header(archive, &entry)
                if status == ARCHIVE_EOF { break }
                guard status == ARCHIVE_OK || status == ARCHIVE_WARN, let entry else { throw failure(archive) }
                guard Int32(archive_entry_filetype(entry)) == AE_IFREG,
                      let raw = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry) else { continue }
                let name = String(cString: raw).replacingOccurrences(of: "\\", with: "/")
                let components = name.split(separator: "/").map(String.init).filter { $0 != ".." && $0 != "." && !$0.isEmpty }
                guard let last = components.last, part(of: last) != nil, !FileArchiveJunk.isJunk(name) else {
                    archive_read_data_skip(archive)
                    continue
                }
                if archive_entry_is_encrypted(entry) != 0 {
                    throw DictionaryError.unsupported(String(localized: "архив защищён паролем"))
                }
                let target = components.reduce(directory) { $0.appendingPathComponent($1) }
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: target.path, contents: nil)
                let handle = try FileHandle(forWritingTo: target)
                defer { try? handle.close() }
                while true {
                    let count = archive_read_data(archive, &buffer, buffer.count)
                    if count == 0 { break }
                    guard count > 0 else { throw failure(archive) }
                    total += Int64(count)
                    guard total <= limit else { throw DictionaryError.unsupported(String(localized: "архив распаковывается больше чем в 4 ГБ")) }
                    try handle.write(contentsOf: buffer[0..<count])
                }
                result.append(target)
            }
        }
        return result
    }

    private static func withArchive(_ url: URL, _ body: (OpaquePointer) throws -> Void) throws {
        guard let archive = archive_read_new() else { throw DictionaryError.unreadable(url.lastPathComponent) }
        defer { archive_read_free(archive) }
        archive_read_support_filter_all(archive)
        archive_read_support_format_zip(archive)
        archive_read_support_format_tar(archive)
        archive_read_support_format_7zip(archive)
        archive_read_support_format_rar(archive)
        archive_read_support_format_rar5(archive)
        guard archive_read_open_filename(archive, url.path, 256 * 1024) == ARCHIVE_OK else { throw failure(archive) }
        try body(archive)
    }

    private static func failure(_ archive: OpaquePointer) -> DictionaryError {
        let message = archive_error_string(archive).map { String(cString: $0) } ?? String(localized: "архив не читается")
        return DictionaryError.unreadable(message)
    }
}

/// Служебное, что архиваторы кладут рядом с содержимым (как `FileArchives.isJunk`).
enum FileArchiveJunk {
    static func isJunk(_ name: String) -> Bool {
        let components = name.split(separator: "/")
        return components.contains { $0 == "__MACOSX" || $0.hasPrefix(".") }
    }
}
