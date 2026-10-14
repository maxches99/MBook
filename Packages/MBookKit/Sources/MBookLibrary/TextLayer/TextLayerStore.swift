import Foundation
import MBookDomain
import MBookFormats
import MBookTypeset

/// Слой текста в библиотеке (ADR-109): хранение рядом с книгой, применение при открытии,
/// перенос мест при смене тумблеров.
extension LibraryStore {
    func textLayerURL(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent(TextLayerSettings.fileName)
    }

    /// Настройки слоя; nil — их никогда не трогали.
    public func textLayerSettings(for bookID: UUID) -> TextLayerSettings? {
        TextLayerSettings.load(from: textLayerURL(bookID))
    }

    /// Документ файла → документ слоя, в котором сохранены места книги.
    func withTextLayer(_ document: any BookDocument, record: BookRecord) async -> any BookDocument {
        guard let layer = record.textLayer, TextLayer.supports(record),
              let settings = textLayerSettings(for: record.id), settings.fingerprint == layer else { return document }
        return await TextLayer.apply(document, settings: settings, hash: record.contentHash)
    }

    /// Книга в нужном слое — для предпросмотра и переноса мест.
    public func openFile(_ record: BookRecord, layer settings: TextLayerSettings?) async throws -> any BookDocument {
        var plain = record
        plain.textLayer = nil
        let file = try await openFile(plain)
        guard let settings else { return file }
        return await TextLayer.apply(file, settings: settings, hash: record.contentHash)
    }

    /// Предпросмотр чистки: правки по видам и примеры. У PDF — по его вёрстке
    /// (`reflow` из настроек), у остальных — по тексту файла.
    public func cleanupPreview(bookID: UUID, settings: TextLayerSettings,
                               progress: (@Sendable (Double) -> Void)? = nil) async throws -> CleanupTally {
        await load()
        guard let record = records.first(where: { $0.id == bookID }) else { return CleanupTally() }
        var base = settings
        base.cleanup = TextCleanupOptions()
        let document = try await openFile(record, layer: base)
        return await CleanedDocument.preview(base: document, options: settings.cleanup, progress: progress)
    }

    /// Похоже ли на дореформенную орфографию.
    public func detectsPrereform(bookID: UUID) async -> Bool {
        await load()
        guard let record = records.first(where: { $0.id == bookID }),
              let document = try? await openFile(record, layer: nil) else { return false }
        return await CleanedDocument.detectsPrereform(document)
    }

    /// Собрать вёрстку PDF заранее (с ходом) — чтобы «Применить» не ждало молча. Идёт
    /// вне актора библиотеки: толстый PDF собирается секунды.
    public nonisolated func prepareReflow(bookID: UUID, stamp: Int, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard let record = await book(id: bookID), record.format == .pdf else { return }
        if ReflowCache.load(hash: record.contentHash, stamp: stamp) != nil { return }
        let url = await fileURL(for: record)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let pdf = try PDFBookDocument(data: data, name: nil)
        _ = try ReflowCache.book(for: pdf, hash: record.contentHash, stamp: stamp, progress: progress)
    }

    /// Новые тумблеры: места чтения, закладки, цитаты, слова, рукописные заметки и слои
    /// чужих заметок переезжают в новый текст; открытая читалка открывает книгу заново
    /// (`libraryChaptersChanged`). Пустые настройки — текст как в файле.
    public func applyTextLayer(_ settings: TextLayerSettings, bookID: UUID) async throws {
        await load()
        guard let record = records.first(where: { $0.id == bookID }), TextLayer.supports(record) else { return }
        var settings = settings
        if record.format != .pdf { settings.reflow = false }
        settings.updatedAt = Date()
        let oldLayer = record.textLayer
        let newLayer = settings.fingerprint
        guard oldLayer != newLayer else {
            try writeTextLayer(settings, bookID: bookID)
            return
        }
        // Места сохранены в слое записи — его и открываем как «старый» текст.
        let previous = textLayerSettings(for: bookID)
        let oldSettings = previous?.fingerprint == oldLayer ? previous : nil
        var oldRecord = record
        oldRecord.textLayer = oldSettings == nil ? nil : oldLayer
        let oldDocument = await withChapterMarkup(try await openFile(record, layer: oldSettings), record: oldRecord)
        let newDocument = await withChapterMarkup(try await openFile(record, layer: newLayer == nil ? nil : settings), record: record)
        let pdfData = (try? await openFile(record, layer: nil) as? PDFBookDocument)?.data
        let relocation = await TextLayerRelocation.make(old: oldDocument, new: newDocument, pdfData: pdfData, hash: record.contentHash)

        let source = annotations(for: bookID)
        var annotations = relocation.apply(to: source)
        var layers = layers(for: bookID)
        for index in layers.indices { layers[index].annotations = relocation.apply(to: layers[index].annotations) }
        let sourceLocator = records.first(where: { $0.id == bookID })?.locator
        var locator = relocation.locator(sourceLocator)
        // Пока переносили, читалка могла записать место или цитату в старом тексте.
        let latest = self.annotations(for: bookID)
        if latest != source { annotations = relocation.apply(to: latest) }
        let latestLocator = records.first(where: { $0.id == bookID })?.locator
        if latestLocator != sourceLocator { locator = relocation.locator(latestLocator) }

        try writeTextLayer(settings, bookID: bookID)
        try save(annotations, for: bookID, notify: false)
        if !layers.isEmpty { try saveLayers(layers, for: bookID) }
        if let index = records.firstIndex(where: { $0.id == bookID }) {
            let oldKey = records[index].layoutKey
            records[index].locator = locator
            if let locator { records[index].progression = locator.progression }
            records[index].textLayer = newLayer
            try save()
            if oldKey != records[index].layoutKey { PaginationCache().removeAll(book: oldKey) }
        }
        notifyChanged(bookID)
        Task { @MainActor in
            NotificationCenter.default.post(name: .libraryChaptersChanged, object: nil, userInfo: ["bookID": bookID])
        }
    }

    private func writeTextLayer(_ settings: TextLayerSettings, bookID: UUID) throws {
        try FileManager.default.createDirectory(at: bookDirectory(bookID), withIntermediateDirectories: true)
        try settings.data().write(to: textLayerURL(bookID), options: .atomic)
    }

    /// Место из читалки — только если оно в том же тексте и той же нарезке, что у книги
    /// сейчас: ключ вёрстки включает и разметку глав, и слой текста.
    public func updateProgress(bookID: UUID, locator: ReadingLocator, layoutKey: String) async {
        await load()
        guard records.first(where: { $0.id == bookID })?.layoutKey == layoutKey else { return }
        await updateProgress(bookID: bookID, locator: locator)
    }

    /// Заметки из читалки — с той же проверкой.
    public func save(_ annotations: BookAnnotations, for bookID: UUID, layoutKey: String) async throws {
        await load()
        guard records.first(where: { $0.id == bookID })?.layoutKey == layoutKey else { return }
        try save(annotations, for: bookID)
    }
}
