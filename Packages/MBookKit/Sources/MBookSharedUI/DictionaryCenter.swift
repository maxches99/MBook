import Foundation
import MBookDictionary
import Observation

/// Офлайн-словари для интерфейса (ADR-086): список, импорт, поиск. Один на
/// приложение — словари общие для всех книг и окон.
@MainActor
@Observable
public final class DictionaryCenter {
    public static let shared = DictionaryCenter()

    public let shelf: DictionaryShelf
    public private(set) var dictionaries: [InstalledDictionary]
    public private(set) var matchesBookLanguage: Bool
    public private(set) var isImporting = false
    /// Итог последнего импорта — показывается алертом там, где файл добавляли.
    public var lastReport: String?

    @ObservationIgnored private var observer: NSObjectProtocol?

    public init(shelf: DictionaryShelf = .shared) {
        self.shelf = shelf
        let installed = DictionaryShelf.installed(in: shelf.directory)
        dictionaries = installed.dictionaries
        matchesBookLanguage = installed.matchesBookLanguage
        // Импорт мимо центра (передача по Wi-Fi) — перечитать список.
        observer = NotificationCenter.default.addObserver(forName: DictionaryShelf.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    /// Есть ли включённые словари: тогда «Словарь» в меню выделения открывает их, а не системный.
    public var hasEnabled: Bool { dictionaries.contains(where: \.isEnabled) }

    public func reload() {
        let installed = DictionaryShelf.installed(in: shelf.directory)
        dictionaries = installed.dictionaries
        matchesBookLanguage = installed.matchesBookLanguage
    }

    /// Файл словаря (часть StarDict, DSL или архив со словарём), а не книга.
    public nonisolated static func isDictionaryFile(_ url: URL) -> Bool {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return DictionaryFiles.isDictionaryFile(url)
    }

    /// Для общего импорта (полка, «Поделиться», перетаскивание): словари — сюда,
    /// остальное (книги) возвращается.
    public func receive(_ urls: [URL]) async -> [URL] {
        let dictionaryFiles = urls.filter(Self.isDictionaryFile)
        guard !dictionaryFiles.isEmpty else { return urls }
        await importFiles(dictionaryFiles)
        return urls.filter { !dictionaryFiles.contains($0) }
    }

    /// `announce` — показать итог алертом на полке (`dictionaryImportAlert`);
    /// экран словарей показывает его сам.
    @discardableResult
    public func importFiles(_ urls: [URL], announce: Bool = true) async -> DictionaryImportReport {
        isImporting = true
        defer { isImporting = false }
        let report = await shelf.importFiles(urls)
        reload()
        if announce, !report.isEmpty { lastReport = report.message }
        return report
    }

    public func lookup(_ term: String, language: String?) async -> DictionaryLookup {
        await shelf.lookup(term, language: language)
    }

    public func setEnabled(_ dictionary: InstalledDictionary, _ enabled: Bool) async {
        try? await shelf.setEnabled(dictionary.id, enabled)
        reload()
    }

    public func setMatchesBookLanguage(_ value: Bool) async {
        try? await shelf.setMatchesBookLanguage(value)
        reload()
    }

    public func move(fromOffsets source: IndexSet, toOffset destination: Int) async {
        var ids = dictionaries.map(\.id)
        ids.move(fromOffsets: source, toOffset: destination)
        dictionaries = ids.compactMap { id in dictionaries.first { $0.id == id } }
        try? await shelf.reorder(ids)
        reload()
    }

    public func setLanguages(_ dictionary: InstalledDictionary, source: String?, target: String?) async {
        try? await shelf.setLanguages(dictionary.id, source: source, target: target)
        reload()
    }

    public func rename(_ dictionary: InstalledDictionary, to name: String) async {
        try? await shelf.rename(dictionary.id, to: name)
        reload()
    }

    public func delete(_ dictionary: InstalledDictionary) async {
        try? await shelf.delete(dictionary.id)
        reload()
    }
}
