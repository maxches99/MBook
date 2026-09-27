import Foundation
import MBookDomain
import MBookFormatEPUB

/// «Архив с одной книгой внутри»: `повесть.txt.zip`, `роман.epub.rar`, `статья.rtf.7z`,
/// FB2.ZIP. Библиотеки и форумы так раздают книги десятилетиями: архив — просто
/// упаковка, читать надо то, что внутри.
public enum ArchivedBook {
    /// Что лежит в архиве.
    public enum Content: Equatable, Sendable {
        /// Книга — путь файла внутри архива.
        case book(String)
        case comic
        case nothing
    }

    /// «Слабые» форматы: рядом с книгой в архиве лежат описания и readme именно
    /// в них, а книга в EPUB или FB2 рядом с `readme.txt` — всё равно одна книга.
    static let weakExtensions: Set<String> = ["txt", "text", "md", "markdown", "html", "htm", "xhtml"]

    /// Какой из форматов одной и той же книги брать, если в архиве их несколько.
    static let preference = ["epub", "fb2", "fbz", "docx", "doc", "azw3", "mobi", "azw", "prc", "odt", "rtf", "pdf",
                             "html", "htm", "xhtml", "md", "markdown", "txt", "text"]

    /// Имена спутников книги: описание раздачи, лицензия, «прочти меня».
    static let companionPattern = try? NSRegularExpression(
        pattern: "^(read[ _-]?me|readme\\d*|info|about|license|licence|copying|changelog|file_id|описание|инфо|прочти|прочитай|лицензия|аннотация)$",
        options: [.caseInsensitive]
    )

    /// Расширение книги у имени внутри архива: `.fb2.zip` — это «fb2.zip», а не «zip».
    /// Звуковые файлы — не книга в упаковке: архив MP3 — это аудиокнига целиком.
    static func bookExtension(_ name: String) -> String? {
        let file = (name as NSString).lastPathComponent.lowercased()
        let ext = (file as NSString).pathExtension
        if BookFormat.audioExtensions.contains(ext) { return nil }
        if BookFormat.fileExtensions.contains(ext) { return ext }
        let inner = ((file as NSString).deletingPathExtension as NSString).pathExtension
        if ["zip", "rar", "7z"].contains(ext), BookFormat.fileExtensions.contains(inner) { return "\(inner).\(ext)" }
        return nil
    }

    /// Имя без всех «книжных» расширений: «Война и мир.fb2.zip» → «война и мир».
    static func stem(_ name: String) -> String {
        var file = (name as NSString).lastPathComponent.lowercased()
        while true {
            let ext = (file as NSString).pathExtension
            guard BookFormat.fileExtensions.contains(ext) || ["zip", "rar", "7z"].contains(ext) else { return file }
            file = (file as NSString).deletingPathExtension
        }
    }

    static func isCompanion(_ name: String) -> Bool {
        let stem = stem(name)
        return companionPattern?.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)) != nil
    }

    /// Разбор содержимого по именам (и размерам) файлов:
    /// - служебное архиваторов не считается (`FileArchives.isJunk`);
    /// - книга в «сильном» формате (EPUB, FB2, MOBI, DOCX, PDF…) — она, даже если
    ///   рядом картинки обложки и `readme.txt`;
    /// - картинки — комикс, если их хотя бы две и они — половина архива
    ///   (`readme.txt` сканлейтеров не делает комикс книгой);
    /// - иначе единственный TXT/HTML/Markdown, не считая описаний и readme; из
    ///   нескольких — тот, что хотя бы вдесятеро больше остальных.
    /// Несколько разных книг — ошибка: какую из них читать, решает человек.
    /// Несколько форматов одной книги (одно имя) — лучший из них.
    public static func classify(_ names: [String], size: (String) -> Int?) throws -> Content {
        let files = names.filter { !FileArchives.isJunk($0) && !$0.hasSuffix("/") }
        let candidates = files.filter { bookExtension($0) != nil }
        let strong = candidates.filter { !weakExtensions.contains(bookExtension($0) ?? "") }
        let images = files.filter(ComicDocument.isImage)

        if !strong.isEmpty { return .book(try single(strong)) }
        if images.count >= 2, images.count * 2 >= files.count { return .comic }

        var weak = candidates
        let meaningful = weak.filter { !isCompanion($0) }
        if !meaningful.isEmpty { weak = meaningful }
        if weak.count > 1 {
            let sorted = weak.sorted { (size($0) ?? 0) > (size($1) ?? 0) }
            if (size(sorted[0]) ?? 0) >= 10 * max(size(sorted[1]) ?? 0, 1) { weak = [sorted[0]] }
        }
        if !weak.isEmpty { return .book(try single(weak)) }
        if !images.isEmpty, images.count * 2 >= files.count { return .comic }
        return .nothing
    }

    /// Одна книга из кандидатов: единственная или лучший формат одного и того же имени.
    private static func single(_ candidates: [String]) throws -> String {
        if candidates.count == 1 { return candidates[0] }
        guard Set(candidates.map(stem)).count == 1 else {
            throw BookError.unsupportedFormat(String(localized: "в архиве несколько книг — распакуйте его и добавьте нужную"))
        }
        func rank(_ name: String) -> Int {
            let ext = bookExtension(name)?.split(separator: ".").first.map(String.init) ?? ""
            return preference.firstIndex(of: ext) ?? preference.count
        }
        return candidates.min { rank($0) < rank($1) } ?? candidates[0]
    }

    /// Книга из архива-упаковки: имя файла внутри и его байты. nil — это не упаковка:
    /// не архив, или архив, который сам и есть книга (EPUB, DOCX, ODT, комикс).
    /// Архив в архиве (`книга.fb2.zip` внутри RAR) распаковывается ещё раз.
    public static func unwrap(_ data: Data, depth: Int = 2) throws -> (name: String, data: Data)? {
        guard depth > 0, let kind = ArchiveKind.detect(data) else { return nil }
        // PDF и MOBI узнаются раньше: имя книги в заголовке MOBI может начинаться с «PK».
        let head = [UInt8](data.prefix(68))
        if head.starts(with: Array("%PDF".utf8)) { return nil }
        if head.count >= 68, String(decoding: head[60..<68], as: UTF8.self) == "BOOKMOBI" { return nil }

        let archive: any FileArchive
        if kind == .zip {
            guard let zip = try? ZIPArchive(data: data) else { return nil }
            if zip.contains("META-INF/container.xml") || zip.contains("word/document.xml")
                || (zip.contains("content.xml") && zip.contains("mimetype")) {
                return nil
            }
            archive = zip
        } else {
            archive = try PackedArchive(data: data, extracting: { _ in false })
        }
        guard case .book(let name) = try classify(archive.fileNames, size: archive.size(of:)) else { return nil }
        let inner = kind == .zip
            ? try archive.data(for: name)
            : try PackedArchive(data: data, extracting: { $0 == name }).data(for: name)
        let file = (name as NSString).lastPathComponent
        return try unwrap(inner, depth: depth - 1) ?? (file, inner)
    }
}
