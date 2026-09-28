import CryptoKit
import Foundation
import MBookAudio
import MBookDomain
import MBookFormatEPUB

/// Что считается аудиокнигой при импорте: звуковой файл или папка со звуком.
/// ZIP с MP3 узнаётся по содержимому (`BookFormatDetector`).
public enum AudiobookSource {
    public static func isAudiobook(_ url: URL) -> Bool {
        if BookFormat.isAudioFile(url) { return true }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return false }
        return !AudiobookLoader.audioFiles(in: url).isEmpty
    }

    /// Хеш аудиокниги. Один файл — как у всех книг, SHA-256 содержимого, но
    /// потоком: M4B бывает на гигабайт. Набор файлов — хеш хешей по порядку:
    /// папка, ZIP с теми же файлами и папка, приехавшая синхронизацией, —
    /// одна и та же книга.
    public static func hash(of files: [URL]) throws -> String {
        let hashes = try files.map(streamingHash)
        if hashes.count == 1 { return hashes[0] }
        return hex(SHA256.hash(data: Data(hashes.joined(separator: "\n").utf8)))
    }

    static func streamingHash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hex(hasher.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

extension LibraryStore {
    /// Имя папки с файлами у книги из нескольких файлов. Синхронизация кладёт
    /// её в общую папку как «book.audiobook», и на другом устройстве она
    /// импортируется как обычная папка с MP3.
    static let audioFolderName = "original.audiobook"

    private static let manifestName = "audiobook.json"

    /// Звуковой файл или папка с файлами.
    func importAudiobook(from url: URL) async throws -> ImportResult {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if isDirectory.boolValue {
            // Папка из iCloud, скачанная не до конца: взять её сейчас — получить
            // другую книгу из части файлов. Заказываем загрузку и ждём следующего раза.
            let pending = FileManager.default.enumerator(atPath: url.path)?.allObjects.compactMap { $0 as? String }
                .filter { ($0 as NSString).lastPathComponent.hasPrefix(".") && $0.hasSuffix(".icloud") } ?? []
            if !pending.isEmpty {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
                throw BookError.resourceMissing(String(localized: "аудиокнига ещё загружается из iCloud"))
            }
            let files = AudiobookLoader.audioFiles(in: url)
            return try await importAudioFiles(files, base: url, title: url.deletingPathExtension().lastPathComponent,
                                              folderCover: AudiobookLoader.folderCover(in: url))
        }
        return try await importAudioFiles([url], base: nil, title: url.deletingPathExtension().lastPathComponent, folderCover: nil)
    }

    /// ZIP с MP3: распаковать во временную папку и взять как папку.
    func importAudiobook(zip data: Data, name: String) async throws -> ImportResult {
        let archive = try ZIPArchive(data: data)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("audiobook-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        for entry in archive.entries.keys where !entry.hasSuffix("/") && !entry.hasPrefix("__MACOSX") {
            let lower = entry.lowercased()
            guard BookFormat.isAudioFile(URL(fileURLWithPath: entry)) || lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
                    || lower.hasSuffix(".png") else { continue }
            // Пути из архива — только внутрь временной папки.
            let parts = entry.split(separator: "/").filter { $0 != ".." && $0 != "." }
            guard !parts.isEmpty else { continue }
            let target = parts.reduce(temporary) { $0.appendingPathComponent(String($1)) }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try archive.data(for: entry).write(to: target)
        }
        let files = AudiobookLoader.audioFiles(in: temporary)
        // Обложку ищем и в корне, и в папке, где лежат сами файлы.
        let cover = AudiobookLoader.folderCover(in: temporary) ?? files.first.flatMap {
            AudiobookLoader.folderCover(in: $0.deletingLastPathComponent())
        }
        return try await importAudioFiles(files, base: temporary, title: (name as NSString).deletingPathExtension, folderCover: cover)
    }

    /// Общий путь: хеш, копия файлов в папку книги, метаданные, запись полки.
    /// `base` — папка, из которой пришли файлы (для книги из нескольких файлов).
    private func importAudioFiles(_ files: [URL], base: URL?, title: String, folderCover: Data?) async throws -> ImportResult {
        await load()
        guard !files.isEmpty else { throw BookError.corrupted(String(localized: "в аудиокниге нет звуковых файлов")) }
        let hash = try AudiobookSource.hash(of: files)
        if let existing = records.first(where: { $0.contentHash == hash }) { return .duplicate(existing) }

        let id = UUID()
        let directory = bookDirectory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            // Имена в папке книги: у одного файла — «original.<расширение>», как у
            // всех книг; у набора — прежние относительные пути внутри своей папки.
            let names: [String]
            if files.count == 1 && base == nil {
                names = ["original.\(files[0].pathExtension.lowercased())"]
            } else {
                let root = (base ?? files[0].deletingLastPathComponent()).standardizedFileURL.path
                names = files.map { file in
                    let relative = file.standardizedFileURL.path.hasPrefix(root)
                        ? String(file.standardizedFileURL.path.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        : file.lastPathComponent
                    return "\(Self.audioFolderName)/\(relative)"
                }
            }
            var size = 0
            for (file, name) in zip(files, names) {
                let target = directory.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: file, to: target)
                size += (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            }
            let copies = names.map { directory.appendingPathComponent($0) }
            let (manifest, artwork) = try await AudiobookLoader.load(files: copies, names: names, fallbackTitle: title)
            try saveManifest(manifest, bookID: id)
            let cover = artwork ?? folderCover
            if let cover { try? cover.write(to: directory.appendingPathComponent("cover.dat")) }

            var record = BookRecord(
                id: id,
                title: manifest.title,
                authors: manifest.authors,
                format: .audio,
                fileName: names.count == 1 && base == nil ? names[0] : Self.audioFolderName,
                fileSize: size,
                contentHash: hash,
                hasCover: cover != nil
            )
            record.narrator = manifest.narrator
            record.audioDuration = manifest.duration
            records.append(record)
            try save()
            return .imported(record)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func openAudiobook(_ record: BookRecord) async throws -> any BookDocument {
        let directory = bookDirectory(record.id)
        if let data = try? Data(contentsOf: directory.appendingPathComponent(Self.manifestName)),
           let manifest = try? JSONDecoder().decode(AudiobookManifest.self, from: data) {
            return AudiobookDocument(manifest: manifest, files: manifest.tracks.map { directory.appendingPathComponent($0.fileName) })
        }
        // Описания нет (приехало старое или повреждено) — разобрать файлы заново.
        let root = directory.appendingPathComponent(record.fileName)
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory)
        let files = isDirectory.boolValue ? AudiobookLoader.audioFiles(in: root) : [root]
        let prefix = directory.standardizedFileURL.path + "/"
        let names = files.map { $0.standardizedFileURL.path.replacingOccurrences(of: prefix, with: "") }
        let (manifest, _) = try await AudiobookLoader.load(files: files, names: names, fallbackTitle: record.title)
        try? saveManifest(manifest, bookID: record.id)
        return AudiobookDocument(manifest: manifest, files: files)
    }

    private func saveManifest(_ manifest: AudiobookManifest, bookID: UUID) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: bookDirectory(bookID).appendingPathComponent(Self.manifestName), options: .atomic)
    }

    // MARK: - Книга и её аудиоверсия

    /// Связать текстовую книгу с аудиоверсией (nil — развязать). Аудиокнига
    /// озвучивает одну книгу: прежняя связь с ней у другой книги снимается.
    public func linkAudiobook(bookID: UUID, audiobookID: UUID?) async {
        await load()
        for index in records.indices where records[index].id == bookID
            || (audiobookID != nil && records[index].audiobookID == audiobookID) {
            records[index].audiobookID = nil
        }
        if let audiobookID, audiobookID != bookID, let index = records.firstIndex(where: { $0.id == bookID }) {
            records[index].audiobookID = audiobookID
        }
        try? save()
    }

    /// Папка аудиокниги. Рядом с её файлами лежат распознанный текст и карта
    /// синхронизации с текстовой книгой (ADR-049): удалили аудиокнигу — ушли и они.
    public func audiobookFolder(_ audiobookID: UUID) -> URL {
        bookDirectory(audiobookID)
    }

    /// Текстовая книга, у которой эта аудиокнига указана аудиоверсией.
    public func textBook(forAudiobook audiobookID: UUID) async -> BookRecord? {
        await load()
        return records.first { $0.audiobookID == audiobookID }
    }
}
