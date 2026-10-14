import Foundation
import MBookSpeech
import MBookTypeset
import Observation

/// Переключатель «Радиоспектакль» в настройках. Выключен по умолчанию: тогда в
/// меню нет «По ролям», и чтение вслух ровно такое, как раньше.
public enum RolePlaySettings {
    public static let enabledKey = "readAloud.roles.enabled"

    public static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }
}

/// Что читать по ролям в главе: куски (предложения, разрезанные по границам
/// речи) и чья реплика каждый кусок.
public struct RoleSpeechPlan: Sendable {
    public let spine: Int
    public let sentences: [SpokenSentence]
    /// Номер реплики для каждого куска; nil — слова автора.
    public let lines: [Int?]
}

/// Разметка одной главы: реплики, кто их говорит, голоса за пол.
struct RoleChapter {
    let script: DialogueScript
    var attributions: [LineAttribution]
    var votes: [String: GenderVotes]
    /// Модель для этой главы уже спрашивали (или спрашивают) в этом сеансе.
    var askedModel = false
}

/// «Радиоспектакль» открытой книги (ADR-104): состав и голоса, разметка глав,
/// модель для неясных реплик. Один на читалку; живёт в `ReadAloudController`.
@MainActor
@Observable
public final class RolePlayController {
    public enum ModelState: Equatable {
        /// Модели нет или она не знает язык книги — работают только ремарки и чередование.
        case unavailable(String)
        case idle
        /// Уточняет реплики главы: готово `done` кусков из `total`.
        case working(done: Int, total: Int)
        case done
    }

    public private(set) var cast = RoleCast()
    public private(set) var voices: [RoleVoice] = []
    public private(set) var modelState = ModelState.idle
    /// Сколько реплик в размеченных главах и сколько из них с известным говорящим — для подписи.
    public private(set) var coverage: (known: Int, total: Int) = (0, 0)

    public var members: [CastMember] { cast.visibleMembers }

    @ObservationIgnored private weak var reader: ReaderViewModel?
    @ObservationIgnored private var matcher = NameMatcher([])
    @ObservationIgnored private var nameList: [String] = []
    @ObservationIgnored private var chapters: [Int: RoleChapter] = [:]
    @ObservationIgnored private var relationVotes: [String: GenderVotes] = [:]
    @ObservationIgnored private var engine: RoleAttributionEngine?
    @ObservationIgnored private var cache: RoleAttributionCache?
    @ObservationIgnored private var modelTask: Task<Void, Never>?
    @ObservationIgnored private var language: String?
    @ObservationIgnored private var prepared = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// Что-то в составе поменялось — читалка переговаривает текущую фразу новым голосом.
    @ObservationIgnored public var onCastChange: (() -> Void)?

    public init(reader: ReaderViewModel) {
        self.reader = reader
    }

    // MARK: - Подготовка

    /// Имена книги, голоса языка, сохранённый состав и модель. Зовём перед первым
    /// чтением по ролям: «Имена» считаются по всей книге один раз.
    public func prepare() async {
        guard let reader else { return }
        let bookLanguage = await reader.recapBookLanguage()
        let languageCode = bookLanguage ?? reader.bookLanguage.map(RecapLanguages.code)
        if !prepared || languageCode != language {
            language = languageCode
            let entries = await reader.names()
            matcher = NameMatcher(entries)
            nameList = entries.prefix(80).map(\.name)
            cast = await Self.loadCast(reader)
            relationVotes = await Self.relationHints(book: reader.record.layoutKey, matcher: matcher)
            cache = RoleAttributionCache(book: reader.record.layoutKey)
            prepared = true
        }
        voices = RoleVoices.available(for: reader.bookLanguage ?? languageCode)
        await prepareModel(language: languageCode)
        assignVoices()
    }

    private func prepareModel(language code: String?) async {
        let system = RecapModels.systemAvailability
        guard system == .available, let model = RecapModels.system(), let cache else {
            engine = nil
            modelState = .unavailable(system.message)
            return
        }
        guard let code, RecapModels.supportedLanguages.contains(code) else {
            engine = nil
            modelState = .unavailable(RecapAvailability.unsupportedLanguage(code ?? "?").message)
            return
        }
        if engine == nil { engine = RoleAttributionEngine(model: model, cache: cache, language: code) }
        if case .unavailable = modelState { modelState = .idle }
    }

    // MARK: - План главы

    /// Куски главы с места `location` и чьи они. Разметка — сразу (ремарки и
    /// чередование), модель — в фоне: её ответы слышны со следующих фраз.
    public func plan(for chapter: TypesetChapter, from location: Int) -> RoleSpeechPlan {
        let spine = chapter.spineIndex
        let text = chapter.attributed.string
        let analysis = chapters[spine] ?? analyze(text: text, spine: spine)
        let sentences = SentenceSplitter.sentences(in: chapter, from: location)
        let pieces = RolePlanner.pieces(sentences, in: text, script: analysis.script)
        askModel(spine: spine, text: text)
        return RoleSpeechPlan(spine: spine, sentences: pieces.map(\.sentence), lines: pieces.map(\.line))
    }

    /// Голос куска: персонаж реплики или рассказчик.
    public func style(spine: Int, line: Int?) -> SpeechStyle? {
        guard let line else {
            return cast.narratorVoiceID.map { SpeechStyle(voiceID: $0) }
        }
        guard let chapter = chapters[spine], chapter.attributions.indices.contains(line),
              let member = cast.member(for: chapter.attributions[line]) else { return nil }
        return SpeechStyle(voiceID: member.voiceID, pitch: member.pitch, rate: member.rate)
    }

    /// Разметить главу: ремарки и чередование плюс то, что модель уже ответила.
    @discardableResult
    func analyze(text: String, spine: Int, cached: [String: ModelLineAnswer] = [:]) -> RoleChapter {
        let script = DialogueMarkup.script(for: text)
        let attributions = SpeakerAttribution.attribute(script, in: text, names: matcher, model: cached)
        let chapter = RoleChapter(script: script, attributions: attributions, votes: votes(for: attributions, text: text),
                                  askedModel: chapters[spine]?.askedModel ?? false)
        chapters[spine] = chapter
        noteCast(chapter)
        return chapter
    }

    /// Разметка главы для экспорта: ответы модели — только из кэша, без новых запросов.
    func exportAnalysis(text: String, spine: Int) async -> RoleChapter {
        if let ready = chapters[spine], ready.askedModel { return ready }
        let script = DialogueMarkup.script(for: text)
        let cached = await cache?.answers(for: script) ?? [:]
        let attributions = SpeakerAttribution.attribute(script, in: text, names: matcher, model: cached)
        let chapter = RoleChapter(script: script, attributions: attributions, votes: votes(for: attributions, text: text))
        noteCast(chapter)
        return chapter
    }

    /// Голоса за пол по главе: ремарки и обращения.
    private func votes(for attributions: [LineAttribution], text: String) -> [String: GenderVotes] {
        var votes = CharacterGenders.votes(from: attributions)
        for (id, vote) in CharacterGenders.titleVotes(in: text, names: matcher) { votes[id, default: GenderVotes()].add(vote) }
        return votes
    }

    /// Учесть главу в составе. Голоса за пол — по всем размеченным главам, плюс
    /// форма имени и «Связи» — по разу на персонажа.
    private func noteCast(_ chapter: RoleChapter) {
        var total: [String: GenderVotes] = [:]
        for other in chapters.values {
            for (id, vote) in other.votes { total[id, default: GenderVotes()].add(vote) }
        }
        if !chapters.values.contains(where: { $0.script == chapter.script }) {
            for (id, vote) in chapter.votes { total[id, default: GenderVotes()].add(vote) }
        }
        var names: [String: String] = [:]
        for attribution in chapters.values.flatMap(\.attributions) + chapter.attributions {
            if let id = attribution.speaker, let name = attribution.name { names[id] = name }
        }
        for (id, name) in names {
            if let form = CharacterGenders.nameFormVote(name, language: language ?? "") {
                total[id, default: GenderVotes()].add(form, weight: 0.3)
            }
            if let hint = relationVotes[id] { total[id, default: GenderVotes()].add(hint) }
        }
        cast.note(chapter.attributions, votes: total)
        assignVoices()
        let all = chapters.values.flatMap(\.attributions)
        coverage = (all.filter { $0.speaker != nil }.count, all.count)
    }

    private func assignVoices() {
        let before = cast
        RoleCasting.assign(&cast, voices: voices, narratorVoiceID: cast.narratorVoiceID ?? RoleVoices.defaultNarrator(for: reader?.bookLanguage))
        if cast != before { save() }
    }

    // MARK: - Модель

    private func askModel(spine: Int, text: String) {
        guard let engine, var chapter = chapters[spine], !chapter.askedModel, modelTask == nil else { return }
        let unresolved = Set(chapter.attributions.indices.filter { chapter.attributions[$0].speaker == nil })
        chapter.askedModel = true
        chapters[spine] = chapter
        guard !unresolved.isEmpty else { return }
        let script = chapter.script
        let names = nameList
        modelState = .working(done: 0, total: 0)
        let progress: RoleAttributionEngine.ProgressHandler = { [weak self] done, total in
            Task { @MainActor in
                if case .working = self?.modelState { self?.modelState = .working(done: done, total: total) }
            }
        }
        modelTask = Task(priority: .utility) { [weak self] in
            let answers = try? await engine.resolve(script: script, text: text, unresolved: unresolved, names: names, progress: progress)
            guard let self else { return }
            self.modelTask = nil
            self.modelState = .done
            guard let answers, !answers.isEmpty else { return }
            var updated = self.analyze(text: text, spine: spine, cached: answers)
            updated.askedModel = true
            self.chapters[spine] = updated
            self.onCastChange?()
        }
    }

    public func stop() {
        modelTask?.cancel()
        modelTask = nil
        if case .working = modelState { modelState = .idle }
    }

    // MARK: - Правки читателя

    public func setVoice(_ voiceID: String?, for id: String) {
        cast.setVoice(voiceID, for: id)
        assignVoices()
        save()
        onCastChange?()
    }

    public func setGender(_ gender: VoiceGender?, for id: String) {
        cast.setGender(gender, for: id)
        assignVoices()
        save()
        onCastChange?()
    }

    public func merge(_ id: String, into target: String) {
        cast.merge(id, into: target)
        save()
        onCastChange?()
    }

    public func unmerge(_ id: String) {
        cast.unmerge(id)
        assignVoices()
        save()
        onCastChange?()
    }

    /// Объединённые с персонажем — для «Разъединить».
    public func merged(into id: String) -> [CastMember] {
        cast.members.values.filter { $0.mergedInto == id }.sorted { $0.name < $1.name }
    }

    public func setNarratorVoice(_ voiceID: String?) {
        cast.narratorVoiceID = voiceID
        save()
        onCastChange?()
    }

    /// Забыть состав и ответы модели: голоса раздаются заново.
    public func reset() async {
        stop()
        cast = RoleCast()
        chapters = [:]
        await cache?.clear()
        save()
        onCastChange?()
    }

    public func voiceName(_ id: String?) -> String? {
        guard let id else { return nil }
        return voices.first { $0.id == id }?.name
    }

    // MARK: - Хранение

    private func save() {
        guard let reader else { return }
        let store = reader.store
        let id = reader.record.id
        let data = try? JSONEncoder().encode(cast)
        // Записи по очереди: позднее состояние не перезапишется ранним.
        let previous = saveTask
        saveTask = Task {
            await previous?.value
            await store.saveRoleCastData(data, for: id)
        }
    }

    private static func loadCast(_ reader: ReaderViewModel) async -> RoleCast {
        await reader.store.roleCastData(for: reader.record.id).flatMap { try? JSONDecoder().decode(RoleCast.self, from: $0) } ?? RoleCast()
    }

    /// Пол из «Связей» (ADR-064), если книгу уже разбирали: «сестра», «муж» — слабая
    /// примета для первого из пары. Читается файл кэша связей как есть, без модели.
    static func relationHints(book: String, matcher: NameMatcher) async -> [String: GenderVotes] {
        struct Stored: Decodable { var entries: [String: ExtractedChunk] }
        let url = RelationsCache(book: book).fileURL
        guard let data = try? Data(contentsOf: url), let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return [:] }
        var result: [String: GenderVotes] = [:]
        for chunk in stored.entries.values {
            for relation in chunk.relations {
                guard let gender = CharacterGenders.relationVote(label: relation.label),
                      let entry = matcher.entry(forName: relation.a) else { continue }
                result[entry.stem.lowercased(), default: GenderVotes()].add(gender, weight: 0.4)
            }
        }
        return result
    }
}
