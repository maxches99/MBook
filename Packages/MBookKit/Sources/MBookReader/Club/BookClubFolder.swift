import Foundation
import MBookLibrary

/// Где лежит клуб (ADR-098). Сейчас — общая папка iCloud Drive или Dropbox; интерфейс
/// и проход не знают, что это папка, тесты подставляют временную.
public protocol BookClubTransport: Sendable {
    func members() async -> [ClubMember]
    func publish(_ member: ClubMember) async throws
    /// Все файлы пометок всех участников.
    func files() async -> [ClubNotesFile]
    /// Свой файл: только своё устройство пишет его.
    func publish(_ file: ClubNotesFile) async throws
}

/// Клуб в папке:
///
///     <папка>/members/<участник>/member.json                          имя и цвет
///     <папка>/members/<участник>/margins/<хеш>/<устройство>.json      пометки к книге
///
/// Каждый пишет только в свой `members/<участник>/` и только файлы своего устройства —
/// одновременных записей одного файла нет, «файл (2)» iCloud Drive не появляется.
/// `member.json` — того же вида, что у общей полки ADR-081: клуб можно завести в той же
/// папке, книги полки лежат в `members/<участник>/<хеш>/`, пометки — рядом в `margins/`.
public struct FolderBookClubTransport: BookClubTransport {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    var membersDirectory: URL { root.appendingPathComponent("members", isDirectory: true) }

    static func safe(_ name: String) -> String {
        // Имена приходят из чужих файлов: без разделителей пути.
        let cleaned = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return cleaned.isEmpty || cleaned == "." || cleaned == ".." ? "_" : cleaned
    }

    func memberDirectory(_ id: String) -> URL {
        membersDirectory.appendingPathComponent(Self.safe(id), isDirectory: true)
    }

    func fileURL(member: String, hash: String, device: String) -> URL {
        memberDirectory(member).appendingPathComponent("margins", isDirectory: true)
            .appendingPathComponent(Self.safe(hash), isDirectory: true)
            .appendingPathComponent("\(Self.safe(device)).json")
    }

    private static func children(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    private var memberIDs: [String] { Self.children(membersDirectory) }

    public func members() async -> [ClubMember] {
        memberIDs.compactMap { id in
            let url = memberDirectory(id).appendingPathComponent("member.json")
            ClubFiles.requestDownloadIfStub(url)
            guard let data = ClubFiles.read(url), let member = try? ClubFiles.decoder.decode(ClubMember.self, from: data) else { return nil }
            // Хозяин — имя папки: файлы пометок ищутся по нему же.
            return member.id == id ? member : ClubMember(id: id, name: member.name, color: member.color, updatedAt: member.updatedAt)
        }
    }

    public func publish(_ member: ClubMember) async throws {
        try ClubFiles.write(member, to: memberDirectory(member.id).appendingPathComponent("member.json"))
    }

    public func files() async -> [ClubNotesFile] {
        var result: [ClubNotesFile] = []
        for member in memberIDs {
            let margins = memberDirectory(member).appendingPathComponent("margins", isDirectory: true)
            for hash in Self.children(margins) {
                let folder = margins.appendingPathComponent(hash, isDirectory: true)
                // Заглушки iCloud «.<имя>.icloud» — заказать загрузку; прочитаются в следующий раз.
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                for name in names where name.hasPrefix(".") && name.hasSuffix(".json.icloud") {
                    let real = String(name.dropFirst().dropLast(".icloud".count))
                    ClubFiles.requestDownloadIfStub(folder.appendingPathComponent(real))
                }
                for name in names where !name.hasPrefix(".") && name.hasSuffix(".json") {
                    guard let data = ClubFiles.read(folder.appendingPathComponent(name)),
                          var file = try? ClubFiles.decoder.decode(ClubNotesFile.self, from: data),
                          file.format <= ClubNotesFile.formatVersion else { continue }
                    // Чей файл — по папке, а не по тому, что написано внутри.
                    file.memberID = member
                    result.append(file)
                }
            }
        }
        return result
    }

    public func publish(_ file: ClubNotesFile) async throws {
        let url = fileURL(member: file.memberID, hash: file.book.hash, device: file.deviceID)
        // То же содержимое — не пишем: iCloud не гоняет файл по сети из-за одной даты.
        if let data = ClubFiles.read(url), let old = try? ClubFiles.decoder.decode(ClubNotesFile.self, from: data) {
            var probe = file
            probe.updatedAt = old.updatedAt
            if (try? ClubFiles.encoder.encode(probe)) == data { return }
        }
        try ClubFiles.write(file, to: url)
    }
}

/// Чтение и запись файлов клуба через координатор — как у общей полки (ADR-081).
enum ClubFiles {
    /// Даты — ISO 8601 с долями секунды; читаются и без долей.
    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let precise = ISO8601DateFormatter()
            precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = precise.date(from: text) ?? ISO8601DateFormatter().date(from: text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Дата не по ISO 8601: \(text)"))
        }
        return decoder
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let precise = ISO8601DateFormatter()
            precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(precise.string(from: date))
        }
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }

    static func read(_ url: URL) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var result: Data?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { url in
            result = try? Data(contentsOf: url)
        }
        return result
    }

    static func write(_ value: some Encodable, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try encoder.encode(value)
        if read(url) == data { return }
        var error: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { url in
            do { try data.write(to: url, options: .atomic) } catch { writeError = error }
        }
        if let error { throw error }
        if let writeError { throw writeError }
    }

    static func requestDownloadIfStub(_ url: URL) {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: url.path) else { return }
        let stub = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
        if manager.fileExists(atPath: stub.path) { try? manager.startDownloadingUbiquitousItem(at: url) }
    }
}
