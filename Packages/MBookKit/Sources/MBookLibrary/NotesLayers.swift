import Foundation
import MBookDomain

extension Notification.Name {
    /// Приложению отдали файл `.mbookshare` (из «Файлов», AirDrop, «Поделиться»): userInfo["url"] — URL.
    /// Ловит `SharedNotesCenter`: разобрать файл и спросить, что с ним делать (ADR-063).
    public static let sharePackageReceived = Notification.Name("MBookSharePackageReceived")
    /// Слои чужих заметок книги изменились: userInfo["bookID"] — UUID.
    public static let notesLayersChanged = Notification.Name("MBookNotesLayersChanged")
}

/// Слой чужих заметок (ADR-063): цитаты, закладки и рукописные заметки, которые
/// прислал другой читатель. Лежит отдельно от ваших (`BookAnnotations`) и с ними не
/// смешивается: слой можно скрыть, удалить или перенести в свои заметки. Смещения —
/// уже в тексте этой копии книги (привязка к тексту, как в ADR-014 и ADR-054).
public struct NotesLayer: Codable, Hashable, Identifiable, Sendable {
    /// Идентификатор файла-присылки: тот же файл, открытый дважды, слой не удваивает.
    public let id: UUID
    /// Кто прислал: устройство отправителя. Новая присылка того же человека
    /// заменяет его прежний слой, а не копится рядом.
    public var senderID: UUID?
    /// Имя из настроек отправителя; необязательное.
    public var author: String?
    public let importedAt: Date
    public var isHidden: Bool
    public var highlights: [Highlight]
    public var bookmarks: [Bookmark]
    public var inks: [InkNote]
    /// Слой участника общей полки (ADR-081), а не присланный файлом: его пишет
    /// синхронизация полки и убирает, когда показ цитат семьи выключают.
    public var familyMemberID: String?

    public init(
        id: UUID = UUID(), senderID: UUID? = nil, author: String? = nil, importedAt: Date = Date(),
        isHidden: Bool = false, highlights: [Highlight] = [], bookmarks: [Bookmark] = [], inks: [InkNote] = []
    ) {
        self.id = id
        self.senderID = senderID
        let name = author?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.author = name?.isEmpty == false ? name : nil
        self.importedAt = importedAt
        self.isHidden = isHidden
        self.highlights = highlights
        self.bookmarks = bookmarks
        self.inks = inks
    }

    /// «Заметки от Анны» или, без имени, «Чужие заметки»; у слоя общей полки — «Цитаты: Анна».
    public var title: String {
        if familyMemberID != nil, let author { return String(localized: "Цитаты: \(author)") }
        if let author { return String(localized: "Заметки от \(author)") }
        return String(localized: "Чужие заметки")
    }

    public var count: Int { highlights.count + bookmarks.count + inks.count }
    public var isEmpty: Bool { count == 0 }

    public var sortedHighlights: [Highlight] {
        highlights.sorted { ($0.spineIndex, $0.startOffset) < ($1.spineIndex, $1.startOffset) }
    }

    public var sortedBookmarks: [Bookmark] {
        bookmarks.sorted { ($0.spineIndex, $0.characterOffset) < ($1.spineIndex, $1.characterOffset) }
    }

    public var sortedInks: [InkNote] {
        inks.sorted { ($0.spineIndex, $0.startOffset) < ($1.spineIndex, $1.startOffset) }
    }

    /// Слой как обычные заметки — чтобы к нему применялось всё, что умеет с ними
    /// перенос мест (новая нарезка на главы, ADR-061).
    public var annotations: BookAnnotations {
        get { BookAnnotations(bookmarks: bookmarks, highlights: highlights, inks: inks) }
        set {
            bookmarks = newValue.bookmarks
            highlights = newValue.highlights
            inks = newValue.inks
        }
    }
}

/// Имя отправителя для файлов «Поделиться книгой с заметками»: из настроек,
/// необязательное. Идентификатор — случайный, живёт на устройстве и нужен только
/// затем, чтобы новая присылка того же человека заменила его прежний слой.
public enum SharingProfile {
    private static let nameKey = "share.senderName"
    private static let idKey = "share.senderID"

    public static func senderName(defaults: UserDefaults = .standard) -> String? {
        let value = defaults.string(forKey: nameKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    public static func setSenderName(_ name: String?, defaults: UserDefaults = .standard) {
        let value = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if value.isEmpty { defaults.removeObject(forKey: nameKey) } else { defaults.set(value, forKey: nameKey) }
    }

    public static func senderID(defaults: UserDefaults = .standard) -> UUID {
        if let text = defaults.string(forKey: idKey), let id = UUID(uuidString: text) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: idKey)
        return id
    }
}

extension LibraryStore {
    private func layersURL(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent("layers.json")
    }

    /// Слои чужих заметок книги. Не синхронизируются между устройствами: каждый
    /// читатель решает про присланное сам.
    public func layers(for bookID: UUID) -> [NotesLayer] {
        guard let data = try? Data(contentsOf: layersURL(bookID)) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return ((try? decoder.decode([NotesLayer].self, from: data)) ?? []).sorted { $0.importedAt < $1.importedAt }
    }

    public func saveLayers(_ layers: [NotesLayer], for bookID: UUID) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: bookDirectory(bookID), withIntermediateDirectories: true)
        if layers.isEmpty {
            try? FileManager.default.removeItem(at: layersURL(bookID))
        } else {
            try encoder.encode(layers).write(to: layersURL(bookID), options: .atomic)
        }
        notifyLayersChanged(bookID)
    }

    /// Слой — новый или пришедший заново: тот же файл и та же рука заменяют прежний
    /// слой (скрытость сохраняется), чужие слои остаются.
    public func addLayer(_ layer: NotesLayer, to bookID: UUID) throws {
        var list = layers(for: bookID)
        var layer = layer
        let replaced = list.filter { $0.id == layer.id || (layer.senderID != nil && $0.senderID == layer.senderID) }
        if let old = replaced.first { layer.isHidden = old.isHidden }
        list.removeAll { candidate in replaced.contains { $0.id == candidate.id } }
        list.append(layer)
        try saveLayers(list, for: bookID)
    }

    public func setLayer(_ layerID: UUID, hidden: Bool, for bookID: UUID) throws {
        var list = layers(for: bookID)
        guard let index = list.firstIndex(where: { $0.id == layerID }) else { return }
        list[index].isHidden = hidden
        try saveLayers(list, for: bookID)
    }

    public func removeLayer(_ layerID: UUID, for bookID: UUID) throws {
        try saveLayers(layers(for: bookID).filter { $0.id != layerID }, for: bookID)
    }

    /// «В мои заметки»: содержимое слоя становится вашими цитатами и закладками —
    /// с новыми id, чтобы синхронизация и слой не путали своё и чужое. Цитата, которая
    /// перекрывается вашей, и закладка на то же место пропускаются. Сам слой остаётся —
    /// его можно удалить отдельно. Возвращает, сколько добавлено.
    @discardableResult
    public func adoptLayer(_ layerID: UUID, for bookID: UUID) throws -> Int {
        guard let layer = layers(for: bookID).first(where: { $0.id == layerID }) else { return 0 }
        var own = annotations(for: bookID)
        var added = 0
        for highlight in layer.sortedHighlights {
            if own.highlights.contains(where: { $0.overlaps(spineIndex: highlight.spineIndex, start: highlight.startOffset, end: highlight.endOffset) }) { continue }
            var copy = highlight.relocated(id: UUID(), spineIndex: highlight.spineIndex, startOffset: highlight.startOffset,
                                           endOffset: highlight.endOffset)
            copy.modifiedAt = Date()
            own.highlights.append(copy)
            added += 1
        }
        for bookmark in layer.sortedBookmarks {
            if own.bookmarks.contains(where: { $0.spineIndex == bookmark.spineIndex && $0.characterOffset == bookmark.characterOffset }) { continue }
            var copy = Bookmark(spineIndex: bookmark.spineIndex, characterOffset: bookmark.characterOffset, elementID: bookmark.elementID,
                                preview: bookmark.preview, note: bookmark.note, createdAt: bookmark.createdAt)
            copy.modifiedAt = Date()
            own.bookmarks.append(copy)
            added += 1
        }
        for ink in layer.inks {
            if own.inks.contains(where: { $0.spineIndex == ink.spineIndex && $0.startOffset == ink.startOffset && $0.drawing == ink.drawing }) { continue }
            var copy = InkNote(spineIndex: ink.spineIndex, startOffset: ink.startOffset, endOffset: ink.endOffset, text: ink.text,
                               placement: ink.placement, drawing: ink.drawing, createdAt: ink.createdAt)
            copy.modifiedAt = Date()
            own.inks.append(copy)
            added += 1
        }
        if added > 0 { try save(own, for: bookID) }
        return added
    }

    nonisolated func notifyLayersChanged(_ bookID: UUID) {
        Task { @MainActor in
            NotificationCenter.default.post(name: .notesLayersChanged, object: nil, userInfo: ["bookID": bookID])
        }
    }
}
