import Foundation
import MBookDomain
import MBookTypeset
import Observation

/// Атлас открытой книги (ADR-101): места из словаря имён на карте мира или на
/// рисунке-карте книги, маршрут персонажа, схема переходов. Всё — только до
/// самого дальнего прочитанного места, пока читатель не попросит «показать всё».
@MainActor
@Observable
public final class AtlasController {
    public enum Phase: Equatable {
        case idle
        /// Читаю книгу: словарь имён и упоминания.
        case reading
        /// Ищу места на карте: `done` из `total`.
        case locating(done: Int, total: Int)
        case ready
    }

    public private(set) var phase = Phase.idle
    /// Геокодер остановился без сети: найдено не всё, догоним в следующий раз.
    public private(set) var isOffline = false
    public private(set) var edits = AtlasEdits()
    /// Все места книги, без порога спойлеров.
    public private(set) var places: [AtlasPlace] = []
    /// Персонажи для маршрута — имена, которые не места.
    public private(set) var characters: [NameIndex.Entry] = []
    /// Рисунки-карты книги, лучший первым.
    public private(set) var mapImages: [AtlasMapImage.Candidate] = []

    /// Что видно на этом месте чтения.
    public private(set) var visiblePlaces: [AtlasPlace] = []
    public private(set) var route: [AtlasRoute.Stop] = []
    public private(set) var edges: [AtlasTransitions.Edge] = []

    /// «Показать всё» — снять порог спойлеров. Не сохраняется: открыли атлас снова — порог на месте.
    public var showsEverything = false {
        didSet { if showsEverything != oldValue { refreshVisible() } }
    }

    /// Чей маршрут показан: ключ имени персонажа.
    public var character: String? {
        didSet { if character != oldValue { refreshVisible() } }
    }

    private let reader: ReaderViewModel
    private let service: AtlasGeocodingService
    private var scan = AtlasScan.empty
    private var candidates: [AtlasCandidates.Candidate] = []
    private var resolved: [String: AtlasResolved] = [:]
    private var placeEntries: [Int: String] = [:]
    private var visitsCache: [String: [AtlasRoute.Visit]] = [:]
    private var language: String?
    private var task: Task<Void, Never>?
    private var isLoaded = false

    /// Геокодер и его кэш — общие на все открытые книги: ограничение частоты одно на приложение.
    private static let sharedService = AtlasGeocodingService(geocoder: SystemAtlasGeocoder(), cache: AtlasGeocodeCache())

    public init(reader: ReaderViewModel, service: AtlasGeocodingService? = nil) {
        self.reader = reader
        self.service = service ?? Self.sharedService
    }

    /// Граница спойлеров; nil — показать всё.
    public var limit: AtlasPosition? {
        showsEverything ? nil : (edits.reached ?? AtlasPosition(spine: 0, offset: 0))
    }

    public var isWorking: Bool {
        switch phase {
        case .reading, .locating: true
        case .idle, .ready: false
        }
    }

    /// Персонажи, которых читатель уже встретил: имя из будущего в списке — тоже спойлер.
    public var visibleCharacters: [NameIndex.Entry] {
        characters.filter { AtlasGate.isVisible(AtlasPosition(spine: $0.firstSpine, offset: $0.firstOffset), limit: limit) }
    }

    /// Мест с точкой на карте мира — видимых сейчас.
    public var locatedPlaces: [AtlasPlace] { visiblePlaces.filter { $0.coordinate != nil } }

    /// Мало реальных мест — открываем рисунок-карту или схему.
    public var isFictional: Bool { AtlasPlace.isMostlyFictional(places) }

    /// Выбранный рисунок-карта: свой выбор читателя или лучший найденный.
    public var mapImage: AtlasMapImage.Candidate? {
        if let chosen = edits.mapImage {
            return chosen.isEmpty ? nil : mapImages.first { $0.resource == chosen }
                ?? AtlasMapImage.Candidate(resource: chosen, spine: 0, caption: nil, score: 0)
        }
        return mapImages.first
    }

    /// Открыли атлас: правки с диска, граница — дальше, если читатель ушёл дальше;
    /// в первый раз — разбор книги и поиск мест.
    public func open() async {
        if !isLoaded {
            edits = AtlasEdits.decode(await reader.store.atlasData(for: reader.record.id))
            isLoaded = true
        }
        let reached = AtlasGate.reached(stored: edits.reached, current: reader.recapLimit.map(AtlasPosition.init))
        if reached != edits.reached {
            edits.reached = reached
            await save()
        }
        if scan.names.isEmpty, task == nil { start() } else { refreshVisible() }
    }

    /// Разобрать книгу и найти места. Повторный вызов — только недостающее: ответы
    /// геокодера лежат в кэше.
    public func start() {
        guard task == nil else { return }
        phase = .reading
        let reader = reader
        let service = service
        task = Task { [weak self] in
            let names = await reader.names()
            let language = await reader.recapBookLanguage()
            let count = reader.spineCount
            let titles = (0..<count).map { reader.title(forSpineIndex: $0) }
            let search = reader.search
            let work = Task.detached(priority: .utility) { () -> (AtlasScan, [AtlasMapImage.Candidate]) in
                var scanner = AtlasScanner(names: names, tagger: AtlasSystemTagger.make(language: language))
                for index in 0..<count {
                    if Task.isCancelled { break }
                    scanner.add(spine: index, text: await search.chapterText(at: index))
                }
                // Рисунок-карта: первые главы, последние (карты в приложениях) и главы
                // со словом «карта» в названии — разбирать всю книгу ради картинок дорого.
                var chapters: [(spine: Int, title: String, node: DocumentNode)] = []
                for index in 0..<count where index < 8 || index >= count - 3 || AtlasMapImage.mentionsMap(titles[index]) {
                    if Task.isCancelled { break }
                    if let node = await reader.chapterNode(at: index) { chapters.append((index, titles[index], node)) }
                }
                return (scanner.finish(), AtlasMapImage.find(in: chapters))
            }
            let (scan, images) = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.language = language
            self.scan = scan
            self.mapImages = images
            self.candidates = AtlasCandidates.select(scan, language: language)
            self.rebuild()
            self.phase = .locating(done: 0, total: self.candidates.count)
            let outcome = try? await service.run(
                self.candidates, language: language,
                progress: { [weak self] done, total in
                    Task { @MainActor in
                        if case .locating = self?.phase { self?.phase = .locating(done: done, total: total) }
                    }
                },
                partial: { [weak self] answers in
                    Task { @MainActor in self?.received(answers) }
                })
            if let outcome {
                self.received(outcome.answers)
                self.isOffline = outcome.isOffline
            }
            self.phase = .ready
            self.task = nil
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
        if isWorking { phase = scan.names.isEmpty ? .idle : .ready }
    }

    private func received(_ answers: [String: [AtlasGeocodeFilter.Answer]]) {
        resolved = AtlasGeocodeFilter.resolve(answers)
        rebuild()
    }

    /// Места из кандидатов, найденного и правок; потом — видимое.
    private func rebuild() {
        places = AtlasPlace.make(candidates: candidates.map(\.key), names: scan.names, resolved: resolved, edits: edits)
        var entries: [Int: String] = [:]
        let keys = Set(places.map(\.key))
        for (number, entry) in scan.names.enumerated() where keys.contains(AtlasPlace.key(entry)) {
            entries[number] = AtlasPlace.key(entry)
        }
        if entries != placeEntries { visitsCache = [:] }
        placeEntries = entries
        characters = AtlasCandidates.characters(scan, places: keys)
        refreshVisible()
    }

    private func refreshVisible() {
        let limit = limit
        visiblePlaces = AtlasGate.places(places, limit: limit)
        let keys = Set(visiblePlaces.map(\.key))
        edges = Array(AtlasTransitions.edges(mentions: scan.mentions, places: placeEntries, limit: limit)
            .filter { keys.contains($0.from) && keys.contains($0.to) }.prefix(80))
        if let character, let number = scan.entry(forKey: character) {
            let visits = visitsCache[character] ?? AtlasRoute.visits(mentions: scan.mentions, character: number, places: placeEntries)
            visitsCache[character] = visits
            route = AtlasGate.route(visits, visiblePlaces: keys, limit: limit)
        } else {
            route = []
        }
    }

    // MARK: - Правки

    public func hide(_ key: String) async {
        edits.hidden.insert(key)
        edits.added.remove(key)
        await commit()
    }

    /// Поставить или поправить точку на карте мира.
    public func pin(_ key: String, at coordinate: AtlasCoordinate) async {
        edits.hidden.remove(key)
        edits.pins[key] = coordinate
        await commit()
    }

    /// Вернуть как было: точка геокодера, место не скрыто.
    public func reset(_ key: String) async {
        edits.reset(key)
        await commit()
    }

    /// Имя из «Имён» — место, хотя по тексту не похоже.
    public func addPlace(_ entry: NameIndex.Entry) async {
        let key = AtlasPlace.key(entry)
        edits.hidden.remove(key)
        edits.added.insert(key)
        await commit()
    }

    public func place(_ key: String, onImageAt point: AtlasImagePoint?) async {
        edits.imagePoints[key] = point
        if point != nil { edits.hidden.remove(key) }
        await commit()
    }

    /// Выбрать рисунок-карту; nil — без рисунка.
    public func chooseImage(_ resource: String?) async {
        edits.mapImage = resource ?? ""
        await commit()
    }

    /// Скрытые места — чтобы вернуть.
    public var hiddenNames: [NameIndex.Entry] {
        scan.names.filter { edits.hidden.contains(AtlasPlace.key($0)) }
    }

    /// Имена, которые можно сделать местом: не места и не скрытые, видимые по порогу.
    public var addableNames: [NameIndex.Entry] {
        let keys = Set(places.map(\.key))
        return scan.names.filter {
            !keys.contains(AtlasPlace.key($0)) && AtlasGate.isVisible(AtlasPosition(spine: $0.firstSpine, offset: $0.firstOffset), limit: limit)
        }
    }

    private func commit() async {
        rebuild()
        await save()
    }

    private func save() async {
        // Одна граница — тоже повод хранить файл: иначе после «назад» спрячется увиденное.
        let data = edits.isEmpty && edits.reached == nil ? nil : edits.encoded()
        await reader.store.saveAtlasData(data, for: reader.record.id)
    }

    // MARK: - Упоминания

    /// Упоминания места до границы, со строчкой текста: тап — переход в книгу.
    public func mentions(of key: String, limit count: Int = 200) async -> [SearchHit] {
        guard let number = scan.entry(forKey: key) else { return [] }
        let mentions = AtlasGate.mentions(scan.mentions.filter { $0.entry == number }, limit: limit).prefix(count)
        var texts: [Int: NSString] = [:]
        var hits: [SearchHit] = []
        for mention in mentions {
            let spine = mention.position.spine
            if texts[spine] == nil {
                let text: String = await reader.search.chapterText(at: spine)
                texts[spine] = text as NSString
            }
            guard let text = texts[spine] else { continue }
            let snippet = AtlasSnippet.make(text: text, offset: mention.position.offset, length: mention.length)
            hits.append(SearchHit(spineIndex: spine, characterOffset: mention.position.offset, length: mention.length,
                                  snippet: snippet.text, highlight: snippet.highlight))
        }
        return hits
    }

    /// Сколько упоминаний места видно на этом месте чтения.
    public func mentionCount(of key: String) -> Int {
        guard let number = scan.entry(forKey: key) else { return 0 }
        return AtlasGate.mentions(scan.mentions.filter { $0.entry == number }, limit: limit).count
    }

    public func go(to hit: SearchHit) async {
        await reader.go(to: hit)
    }

    public func chapterTitle(_ spine: Int) -> String {
        reader.title(forSpineIndex: spine)
    }

    public func imageData(_ resource: String) async -> Data? {
        await reader.resourceData(resource)
    }

    public func name(of key: String) -> String {
        places.first { $0.key == key }?.name ?? scan.names.first { AtlasPlace.key($0) == key }?.name ?? key
    }
}
