import Foundation

/// Установленный словарь — запись реестра.
public struct InstalledDictionary: Codable, Sendable, Hashable, Identifiable {
    public enum Format: String, Codable, Sendable {
        case starDict, dsl

        public var title: String {
            switch self {
            case .starDict: "StarDict"
            case .dsl: "Lingvo DSL"
            }
        }
    }

    public var id: UUID
    public var name: String
    public var format: Format
    /// Язык слов (откуда переводим) и язык статей — двухбуквенные коды; nil — не знаем.
    public var sourceLanguage: String?
    public var targetLanguage: String?
    /// Сколько ключей в индексе (заголовки, варианты, синонимы).
    public var entryCount: Int
    /// Место на диске: индекс и статьи.
    public var bytes: Int64
    public var isEnabled: Bool
    public var addedAt: Date
    /// Файл статей в папке словаря: `data.dict`, `data.dict.dz`, `articles.txt`.
    public var dataFile: String
    /// `sametypesequence` StarDict.
    public var sameTypeSequence: String?
    /// Под каким именем файла пришёл — для повторного импорта и подсказок.
    public var originalName: String

    public var languagePair: String? {
        guard sourceLanguage != nil || targetLanguage != nil else { return nil }
        return "\(sourceLanguage?.uppercased() ?? "?") → \(targetLanguage?.uppercased() ?? "?")"
    }
}

/// Статья, найденная в одном словаре.
public struct DictionaryArticle: Sendable, Hashable, Identifiable {
    public var id: String { "\(dictionaryID.uuidString)#\(offset)" }
    public var dictionaryID: UUID
    public var dictionaryName: String
    public var headword: String
    public var text: ArticleText
    var offset: UInt64
}

/// Ответ на поиск: статьи всех подходящих словарей по порядку пользователя.
public struct DictionaryLookup: Sendable, Equatable {
    public var term: String
    /// Слово, по которому нашлось, если не по выделенному («Наташу» → «наташа»).
    public var form: String?
    public var articles: [DictionaryArticle]
    /// Если ничего не нашлось — слова словарей, начинающиеся так же.
    public var suggestions: [String]
    /// Сколько словарей искали.
    public var searchedCount: Int

    public static func == (lhs: DictionaryLookup, rhs: DictionaryLookup) -> Bool {
        lhs.term == rhs.term && lhs.form == rhs.form && lhs.articles == rhs.articles && lhs.suggestions == rhs.suggestions
    }
}

/// Итог импорта пачки файлов.
public struct DictionaryImportReport: Sendable, Equatable {
    public var added: [InstalledDictionary] = []
    /// Такой словарь уже стоит.
    public var duplicates: [String] = []
    /// Части StarDict, которым не хватает пары: «Mueller7: нет .idx».
    public var waiting: [String] = []
    public var failures: [String] = []

    public var isEmpty: Bool { added.isEmpty && duplicates.isEmpty && waiting.isEmpty && failures.isEmpty }

    /// Строка для пользователя.
    public var message: String {
        var lines: [String] = []
        if !added.isEmpty {
            lines.append(String(localized: "Добавлены словари: \(added.map { "«\($0.name)»" }.joined(separator: ", "))."))
        }
        if !duplicates.isEmpty {
            lines.append(String(localized: "Уже установлены: \(duplicates.map { "«\($0)»" }.joined(separator: ", "))."))
        }
        lines += waiting
        lines += failures
        return lines.joined(separator: "\n")
    }
}

/// Офлайн-словари: реестр, импорт, поиск. Каждый словарь — папка с нашим
/// индексом (`index.mbdx`) и файлом статей; реестр — `registry.json` с порядком.
public actor DictionaryShelf {
    struct Registry: Codable, Sendable {
        var dictionaries: [InstalledDictionary] = []
        /// Искать только в словарях с языком книги (если такие есть).
        var matchesBookLanguage = true
    }

    public nonisolated let directory: URL
    private var registry: Registry
    private var open: [UUID: OpenDictionary] = [:]
    private let lemmatizer: WordForms.Lemmatizer

    public static let shared = DictionaryShelf()

    /// Словари добавились — для экранов, которые держат список у себя.
    public static let didChange = Notification.Name("MBookDictionariesDidChange")

    public static func defaultDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("MBook/Dictionaries", isDirectory: true)
    }

    public init(directory: URL? = nil, lemmatizer: @escaping WordForms.Lemmatizer = WordForms.systemLemmatizer) {
        let directory = directory ?? Self.defaultDirectory()
        self.directory = directory
        self.lemmatizer = lemmatizer
        registry = Self.loadRegistry(in: directory)
    }

    /// Реестр с диска без актора — для первого показа настроек и меню выделения.
    public nonisolated static func installed(in directory: URL? = nil) -> (dictionaries: [InstalledDictionary], matchesBookLanguage: Bool) {
        let registry = loadRegistry(in: directory ?? defaultDirectory())
        return (registry.dictionaries, registry.matchesBookLanguage)
    }

    private static func loadRegistry(in directory: URL) -> Registry {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("registry.json")),
              let registry = try? decoder.decode(Registry.self, from: data) else { return Registry() }
        return registry
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(registry).write(to: directory.appendingPathComponent("registry.json"), options: .atomic)
    }

    // MARK: - Список

    public func dictionaries() -> [InstalledDictionary] { registry.dictionaries }

    public var matchesBookLanguage: Bool { registry.matchesBookLanguage }

    public func setMatchesBookLanguage(_ value: Bool) throws {
        registry.matchesBookLanguage = value
        try save()
    }

    public func setEnabled(_ id: UUID, _ enabled: Bool) throws {
        guard let index = registry.dictionaries.firstIndex(where: { $0.id == id }) else { return }
        registry.dictionaries[index].isEnabled = enabled
        try save()
    }

    public func setLanguages(_ id: UUID, source: String?, target: String?) throws {
        guard let index = registry.dictionaries.firstIndex(where: { $0.id == id }) else { return }
        registry.dictionaries[index].sourceLanguage = source
        registry.dictionaries[index].targetLanguage = target
        try save()
    }

    public func rename(_ id: UUID, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = registry.dictionaries.firstIndex(where: { $0.id == id }) else { return }
        registry.dictionaries[index].name = trimmed
        try save()
    }

    /// Новый порядок — ids сверху вниз; кого нет в списке — в конец, как были.
    public func reorder(_ ids: [UUID]) throws {
        var ordered = ids.compactMap { id in registry.dictionaries.first { $0.id == id } }
        ordered += registry.dictionaries.filter { !ids.contains($0.id) }
        registry.dictionaries = ordered
        try save()
    }

    public func delete(_ id: UUID) throws {
        registry.dictionaries.removeAll { $0.id == id }
        open[id] = nil
        try save()
        try? FileManager.default.removeItem(at: folder(id))
    }

    private func folder(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString, isDirectory: true) }

    private var stagingDirectory: URL { directory.appendingPathComponent(".staging", isDirectory: true) }

    // MARK: - Импорт

    /// Файлы словарей любым путём: «Файлы», «Поделиться», Wi-Fi, перетаскивание.
    /// DSL — сразу; части StarDict ждут друг друга в «предбаннике», пока не
    /// соберутся `.ifo`, `.idx` и `.dict` с одним именем (их могут прислать
    /// по одному); архивы распаковываются во временную папку.
    public func importFiles(_ urls: [URL]) async -> DictionaryImportReport {
        var report = DictionaryImportReport()
        let manager = FileManager.default
        try? manager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        sweepStaging()
        let temporary = manager.temporaryDirectory.appendingPathComponent("mbook-dictionaries-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: temporary) }

        var dsl: [URL] = []
        var stagedBases: [String] = []
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                var files: [URL] = []
                if DictionaryFiles.isArchive(url) {
                    files = try DictionaryFiles.extract(url, to: temporary.appendingPathComponent(UUID().uuidString))
                    if files.isEmpty {
                        report.failures.append(String(localized: "\(url.lastPathComponent): в архиве нет словаря StarDict или DSL"))
                    }
                } else {
                    files = [url]
                }
                for file in files {
                    guard let part = DictionaryFiles.part(of: file.lastPathComponent) else {
                        report.failures.append(String(localized: "\(file.lastPathComponent): не словарь"))
                        continue
                    }
                    switch part {
                    case .dsl, .dslDz:
                        if DictionaryFiles.isAbbreviations(file.lastPathComponent) { continue }
                        // Источник может исчезнуть после возврата (входящие, Wi-Fi) — копия.
                        let copy = temporary.appendingPathComponent(UUID().uuidString).appendingPathComponent(file.lastPathComponent)
                        try manager.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try manager.copyItem(at: file, to: copy)
                        dsl.append(copy)
                    default:
                        let target = stagingDirectory.appendingPathComponent(file.lastPathComponent)
                        try? manager.removeItem(at: target)
                        try manager.copyItem(at: file, to: target)
                        stagedBases.append(DictionaryFiles.baseName(file.lastPathComponent))
                    }
                }
            } catch {
                report.failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        for file in dsl {
            do {
                try importDSL(file, report: &report)
            } catch {
                report.failures.append("\(DictionaryFiles.baseName(file.lastPathComponent)): \(error.localizedDescription)")
            }
        }
        assembleStarDict(touched: stagedBases, report: &report)
        if !report.added.isEmpty { NotificationCenter.default.post(name: Self.didChange, object: nil) }
        return report
    }

    /// Части StarDict в предбаннике старше суток — забытые, удалить.
    private func sweepStaging() {
        let manager = FileManager.default
        let limit = Date().addingTimeInterval(-86_400)
        for name in (try? manager.contentsOfDirectory(atPath: stagingDirectory.path)) ?? [] {
            let url = stagingDirectory.appendingPathComponent(name)
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if date < limit { try? manager.removeItem(at: url) }
        }
    }

    private func assembleStarDict(touched: [String], report: inout DictionaryImportReport) {
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: stagingDirectory.path)) ?? []
        var groups: [String: [DictionaryFiles.Part: URL]] = [:]
        for name in names {
            guard let part = DictionaryFiles.part(of: name) else { continue }
            groups[DictionaryFiles.baseName(name), default: [:]][part] = stagingDirectory.appendingPathComponent(name)
        }
        // В том порядке, в каком прислали; давние части — после.
        func rank(_ base: String) -> Int { touched.firstIndex(of: base) ?? touched.count }
        for (base, parts) in groups.sorted(by: { (rank($0.key), $0.key) < (rank($1.key), $1.key) }) {
            let ifo = parts[.ifo]
            let idx = parts[.idx] ?? parts[.idxGz]
            let dict = parts[.dict] ?? parts[.dictDz]
            guard let ifo, let idx, let dict else {
                guard touched.contains(base) else { continue }
                var missing: [String] = []
                if ifo == nil { missing.append(".ifo") }
                if idx == nil { missing.append(".idx") }
                if dict == nil { missing.append(".dict") }
                report.waiting.append(String(localized: "\(base): не хватает \(missing.joined(separator: ", ")) — добавьте эти файлы, части подождут сутки."))
                continue
            }
            do {
                try importStarDict(ifo: ifo, idx: idx, dict: dict, syn: parts[.syn] ?? parts[.synDz], report: &report)
            } catch {
                report.failures.append("\(base): \(error.localizedDescription)")
            }
            for url in parts.values { try? manager.removeItem(at: url) }
        }
    }

    private func isDuplicate(name: String, format: InstalledDictionary.Format, entries: Int) -> Bool {
        registry.dictionaries.contains { $0.name == name && $0.format == format && $0.entryCount == entries }
    }

    private func finishInstall(_ item: InstalledDictionary, folder: URL, report: inout DictionaryImportReport) throws {
        var item = item
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = folder
        try? excluded.setResourceValues(values)
        item.bytes = Self.allocatedSize(of: folder)
        registry.dictionaries.append(item)
        try save()
        report.added.append(item)
    }

    private func importStarDict(ifo: URL, idx: URL, dict: URL, syn: URL?, report: inout DictionaryImportReport) throws {
        let manager = FileManager.default
        let info = try StarDict.parseInfo(Data(contentsOf: ifo))
        var idxData = try Data(contentsOf: idx, options: .alwaysMapped)
        if DictionaryFiles.part(of: idx.lastPathComponent) == .idxGz { idxData = try GZip.inflate(idxData) }
        var items = try StarDict.parseIndex(idxData, offsetBits: info.offsetBits)
        idxData = Data()
        guard !items.isEmpty else { throw DictionaryError.empty(info.bookName) }
        if let syn {
            var synData = try Data(contentsOf: syn, options: .alwaysMapped)
            if DictionaryFiles.part(of: syn.lastPathComponent) == .synDz { synData = try GZip.inflate(synData) }
            let base = items
            for synonym in (try? StarDict.parseSynonyms(synData)) ?? [] where synonym.index < base.count {
                let target = base[synonym.index]
                items.append(DictionaryIndex.Item(headword: target.headword, offset: target.offset, length: target.length, lookupKey: synonym.word))
            }
        }
        if registry.dictionaries.contains(where: {
            $0.name == info.bookName && $0.format == .starDict && $0.originalName == ifo.lastPathComponent
        }) {
            report.duplicates.append(info.bookName)
            return
        }

        let id = UUID()
        let folder = folder(id)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            // Статьи: dictzip остаётся сжатым (читается кусками), обычный gzip распаковывается.
            let dataFile: String
            if DictionaryFiles.part(of: dict.lastPathComponent) == .dictDz {
                if (try? DictZipReader(url: dict)) != nil {
                    dataFile = "data.dict.dz"
                    try manager.copyItem(at: dict, to: folder.appendingPathComponent(dataFile))
                } else {
                    dataFile = "data.dict"
                    try GZip.inflate(file: dict, to: folder.appendingPathComponent(dataFile))
                }
            } else {
                dataFile = "data.dict"
                try manager.copyItem(at: dict, to: folder.appendingPathComponent(dataFile))
            }
            let count = try DictionaryIndex.write(items, to: folder.appendingPathComponent("index.mbdx"))
            if isDuplicate(name: info.bookName, format: .starDict, entries: count) {
                try? manager.removeItem(at: folder)
                report.duplicates.append(info.bookName)
                return
            }
            var item = InstalledDictionary(
                id: id, name: info.bookName, format: .starDict, sourceLanguage: info.languages?.0, targetLanguage: info.languages?.1,
                entryCount: count, bytes: 0, isEnabled: true, addedAt: Date(), dataFile: dataFile,
                sameTypeSequence: info.sameTypeSequence, originalName: ifo.lastPathComponent
            )
            if item.sourceLanguage == nil, let pair = DictionaryLanguages.pair(fromName: info.bookName) ?? DictionaryLanguages.pair(fromName: ifo.lastPathComponent) {
                item.sourceLanguage = pair.0
                item.targetLanguage = pair.1
            }
            if item.sourceLanguage == nil {
                try guessLanguages(&item, folder: folder, sample: items)
            }
            try finishInstall(item, folder: folder, report: &report)
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    /// Языки по образцу: заголовки и тексты пары десятков статей из середины.
    private func guessLanguages(_ item: inout InstalledDictionary, folder: URL, sample items: [DictionaryIndex.Item]) throws {
        let reader = try OpenDictionary(info: item, folder: folder)
        let step = max(1, items.count / 40)
        let picked = stride(from: 0, to: items.count, by: step).prefix(40).map { items[$0] }
        item.sourceLanguage = DictionaryLanguages.guess(picked.map(\.headword))
        let texts = picked.prefix(20).compactMap { try? reader.article(offset: $0.offset, length: $0.length).plainText }
        item.targetLanguage = DictionaryLanguages.guess(texts.map { String($0.prefix(200)) })
    }

    private func importDSL(_ source: URL, report: inout DictionaryImportReport) throws {
        let manager = FileManager.default
        var file = source
        if DictionaryFiles.part(of: source.lastPathComponent) == .dslDz || GZip.isGZip(source) {
            file = source.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".dsl")
            try GZip.inflate(file: source, to: file)
        }
        let id = UUID()
        let folder = folder(id)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let articlesURL = folder.appendingPathComponent("articles.txt")
            manager.createFile(atPath: articlesURL.path, contents: nil)
            let output = try FileHandle(forWritingTo: articlesURL)
            var buffer = Data()
            var written: UInt64 = 0
            var items: [DictionaryIndex.Item] = []
            var header = DSL.Header()
            var sample: (heads: [String], bodies: [String]) = ([], [])
            try DSL.parse(url: file, header: &header) { card in
                let heads = card.headwords.map(DSL.headword)
                guard let main = heads.first?.display else { return }
                let text = ([main] + card.body).joined(separator: "\n")
                let bytes = Data(text.utf8)
                let offset = written + UInt64(buffer.count)
                buffer.append(bytes)
                if buffer.count > 1 << 20 {
                    try output.write(contentsOf: buffer)
                    written += UInt64(buffer.count)
                    buffer.removeAll(keepingCapacity: true)
                }
                let length = UInt32(clamping: bytes.count)
                for head in heads {
                    for key in head.keys {
                        items.append(DictionaryIndex.Item(headword: head.display, offset: offset, length: length, lookupKey: key))
                    }
                }
                // Подстатьи «@ слово» ищутся тоже — ведут к карточке целиком.
                for line in card.body where line.hasPrefix("@") {
                    let sub = DSL.headword(String(line.dropFirst()).trimmingCharacters(in: .whitespaces))
                    for key in sub.keys {
                        items.append(DictionaryIndex.Item(headword: sub.display, offset: offset, length: length, lookupKey: key))
                    }
                }
                if items.count % 97 == 1, sample.heads.count < 40 {
                    sample.heads.append(main)
                    sample.bodies.append(String(card.body.joined(separator: " ").prefix(200)))
                }
            }
            try output.write(contentsOf: buffer)
            try output.close()
            if file != source { try? manager.removeItem(at: file) }

            let base = DictionaryFiles.baseName(source.lastPathComponent)
            let name = header.name ?? base
            guard !items.isEmpty else { throw DictionaryError.empty(name) }
            let count = try DictionaryIndex.write(items, to: folder.appendingPathComponent("index.mbdx"))
            if isDuplicate(name: name, format: .dsl, entries: count) {
                try? manager.removeItem(at: folder)
                report.duplicates.append(name)
                return
            }
            var item = InstalledDictionary(
                id: id, name: name, format: .dsl,
                sourceLanguage: DictionaryLanguages.code(lingvoName: header.indexLanguage),
                targetLanguage: DictionaryLanguages.code(lingvoName: header.contentsLanguage),
                entryCount: count, bytes: 0, isEnabled: true, addedAt: Date(), dataFile: "articles.txt",
                sameTypeSequence: nil, originalName: source.lastPathComponent
            )
            if item.sourceLanguage == nil, let pair = DictionaryLanguages.pair(fromName: name) {
                item.sourceLanguage = pair.0
                item.targetLanguage = pair.1
            }
            if item.sourceLanguage == nil { item.sourceLanguage = DictionaryLanguages.guess(sample.heads) }
            if item.targetLanguage == nil {
                let plain = sample.bodies.map { DSL.render(body: [$0], headword: "").plainText }
                item.targetLanguage = DictionaryLanguages.guess(plain)
            }
            try finishInstall(item, folder: folder, report: &report)
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    static func allocatedSize(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let item as URL in enumerator {
            guard let values = try? item.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return total
    }

    // MARK: - Поиск

    private func reader(_ info: InstalledDictionary) -> OpenDictionary? {
        if let reader = open[info.id] { return reader }
        guard let reader = try? OpenDictionary(info: info, folder: folder(info.id)) else { return nil }
        open[info.id] = reader
        return reader
    }

    /// Включённые словари по порядку; с языком книги — сначала те, у кого он
    /// языком слов (и те, чей язык неизвестен). Остальные — запасом, если в
    /// подходящих не нашлось.
    func selection(for language: String?) -> (primary: [InstalledDictionary], rest: [InstalledDictionary]) {
        let enabled = registry.dictionaries.filter(\.isEnabled)
        guard registry.matchesBookLanguage, let language = DictionaryLanguages.normalize(language),
              enabled.contains(where: { $0.sourceLanguage == language }) else { return (enabled, []) }
        let primary = enabled.filter { $0.sourceLanguage == nil || $0.sourceLanguage == language }
        return (primary, enabled.filter { !primary.contains($0) })
    }

    public func hasEnabledDictionaries() -> Bool { registry.dictionaries.contains(where: \.isEnabled) }

    /// Статьи слова. Порядок попыток: как выделено; лемма системы; правила
    /// окончаний; основа с поиском по началу ключа (кириллица). Первая форма, по
    /// которой нашлось хоть что-то, — ответ. Ничего — подсказки по началу слова.
    public func lookup(_ raw: String, language: String? = nil) -> DictionaryLookup {
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters).subtracting(CharacterSet(charactersIn: "-'")))
        let selection = selection(for: language)
        var result = DictionaryLookup(term: term, form: nil, articles: [], suggestions: [], searchedCount: selection.primary.count)
        guard !term.isEmpty, !selection.primary.isEmpty else { return result }

        for group in [selection.primary, selection.rest] where !group.isEmpty {
            let readers = group.compactMap { info in reader(info).map { (info, $0) } }
            var forms: [String] = [term]
            if let lemma = lemmatizer(term, DictionaryLanguages.normalize(language)), DictionaryKey.fold(lemma) != DictionaryKey.fold(term) {
                forms.append(lemma)
            }
            forms += WordForms.ruleCandidates(for: term)
            var tried = Set<String>()
            for form in forms where tried.insert(DictionaryKey.fold(form)).inserted {
                let articles = articles(for: form, in: readers)
                if !articles.isEmpty {
                    result.articles = articles
                    result.form = form == term ? nil : form.lowercased()
                    result.searchedCount = group.count
                    return result
                }
            }
            if let stem = WordForms.stem(for: term) {
                let keys = readers.flatMap { $0.1.index.prefix(stem, limit: 40).map(\.key) }
                if let best = WordForms.bestByStem(DictionaryKey.fold(stem), keys: keys), tried.insert(best).inserted {
                    let articles = articles(for: best, in: readers)
                    if !articles.isEmpty {
                        result.articles = articles
                        result.form = best
                        result.searchedCount = group.count
                        return result
                    }
                }
            }
        }
        // Не нашлось: похожие по началу слова.
        let readers = selection.primary.compactMap(reader)
        var seen = Set<String>()
        var prefix = term
        while result.suggestions.isEmpty, prefix.count >= 3 {
            for reader in readers {
                for entry in reader.index.prefix(prefix, limit: 12) where seen.insert(entry.key).inserted {
                    result.suggestions.append(entry.headword)
                }
            }
            prefix.removeLast()
        }
        result.suggestions = Array(result.suggestions.prefix(12))
        return result
    }

    private func articles(for word: String, in readers: [(InstalledDictionary, OpenDictionary)]) -> [DictionaryArticle] {
        var result: [DictionaryArticle] = []
        for (info, reader) in readers {
            var seen = Set<UInt64>()
            for entry in reader.index.find(word) where seen.insert(entry.offset).inserted {
                guard let text = try? reader.article(offset: entry.offset, length: entry.length), !text.isEmpty else { continue }
                result.append(DictionaryArticle(dictionaryID: info.id, dictionaryName: info.name, headword: entry.headword, text: text, offset: entry.offset))
            }
        }
        return result
    }
}

/// Открытый словарь: индекс и статьи отображены в память (dictzip — кусками).
final class OpenDictionary: @unchecked Sendable {
    let info: InstalledDictionary
    let index: DictionaryIndex
    private let plain: Data?
    private let dictZip: DictZipReader?

    init(info: InstalledDictionary, folder: URL) throws {
        self.info = info
        index = try DictionaryIndex(url: folder.appendingPathComponent("index.mbdx"))
        let dataURL = folder.appendingPathComponent(info.dataFile)
        if info.dataFile.hasSuffix(".dz") {
            guard let reader = try DictZipReader(url: dataURL) else { throw DictionaryError.unreadable(info.dataFile) }
            dictZip = reader
            plain = nil
        } else {
            plain = try Data(contentsOf: dataURL, options: .alwaysMapped)
            dictZip = nil
        }
    }

    func rawArticle(offset: UInt64, length: UInt32) throws -> Data {
        if let dictZip { return try dictZip.read(offset: Int(offset), length: Int(length)) }
        guard let plain, Int(offset) + Int(length) <= plain.count else { throw DictionaryError.unreadable(info.dataFile) }
        let start = plain.startIndex + Int(offset)
        return Data(plain[start..<start + Int(length)])
    }

    func article(offset: UInt64, length: UInt32) throws -> ArticleText {
        let data = try rawArticle(offset: offset, length: length)
        switch info.format {
        case .starDict:
            return StarDict.render(data, sameTypeSequence: info.sameTypeSequence)
        case .dsl:
            let text = String(decoding: data, as: UTF8.self)
            var lines = text.components(separatedBy: "\n")
            let head = lines.isEmpty ? "" : lines.removeFirst()
            return DSL.render(body: lines, headword: head)
        }
    }
}
