import Foundation
import MBookAudio

/// Предложение на шкале времени (ADR-117): из карты «читать и слушать» (секунды
/// аудиокниги) или из истории чтения вслух (секунды на часах).
public struct MomentSentence: Equatable, Sendable {
    public var spine: Int
    /// Смещение и длина — в знаках текста главы без переносов, как у закладки.
    public var offset: Int
    public var length: Int
    public var start: Double
    /// Конец; nil — ещё звучит и длина неизвестна (чтение вслух).
    public var end: Double?

    public init(spine: Int, offset: Int, length: Int, start: Double, end: Double?) {
        self.spine = spine
        self.offset = offset
        self.length = length
        self.start = start
        self.end = end
    }
}

/// Правило отката «на мысль раньше». Все длительности — в секундах настоящего
/// времени: на скорости 1,5× фраза короче по часам, и шкала делится на скорость.
public struct MomentRule: Equatable, Sendable {
    /// От услышанного до нажатия: мысль — о том, что звучало чуть раньше.
    public var reaction: Double
    /// «Самое начало фразы» — первые столько секунд звучания…
    public var head: Double
    /// …но не больше такой доли фразы: у короткой фразы и начало короче.
    public var headFraction: Double
    /// Фраза короче — ремарка, «— Да.»: через неё шагаем ещё на одну назад.
    public var short: Double
    /// Не дальше стольких предложений назад от звучащего.
    public var maxBack: Int
    /// Аудиокнига без текста: закладка на столько секунд раньше нажатия (с реакцией).
    public var audioLead: Double

    public init(reaction: Double = 1, head: Double = 2, headFraction: Double = 0.5, short: Double = 1.5,
                maxBack: Int = 2, audioLead: Double = 3) {
        self.reaction = reaction
        self.head = head
        self.headFraction = headFraction
        self.short = short
        self.maxBack = maxBack
        self.audioLead = audioLead
    }

    public static let standard = MomentRule()
}

/// Куда встаёт отметка момента. Правило:
/// 1. Мысль — о том, что прозвучало за `reaction` до нажатия (с поправкой на скорость).
///    Если тогда звучало прошлое предложение — берём его.
/// 2. Если и это мгновение — в самом начале фразы (первые `head` секунд, но не больше
///    `headFraction` её длины), фраза только началась: мысль о предыдущей — шаг назад.
/// 3. Если предыдущая короче `short` («— Да, — сказал он.»), шаг ещё на одну.
/// Всего не больше `maxBack` предложений назад и никогда — в другую главу: пауза между
/// главами у чтеца длиннее реакции, а закладка на начале главы и так рядом.
public enum MomentPlacement {
    public struct Pick: Equatable, Sendable {
        /// Номер выбранного предложения в переданном списке.
        public var index: Int
        /// На сколько предложений назад от звучащего.
        public var back: Int
    }

    /// `sentences` — по порядку, `current` — звучащее при нажатии, `time` — когда нажали
    /// (в единицах шкалы предложений), `rate` — сколько единиц шкалы проходит за секунду.
    public static func pick(_ sentences: [MomentSentence], current: Int, time: Double, rate: Double = 1,
                            rule: MomentRule = .standard) -> Pick {
        guard !sentences.isEmpty else { return Pick(index: 0, back: 0) }
        let current = min(max(current, 0), sentences.count - 1)
        let rate = max(rate, 0.1)
        let spine = sentences[current].spine
        var index = current
        func canStepBack() -> Bool {
            index > 0 && current - index < rule.maxBack && sentences[index - 1].spine == spine
        }
        let heard = time - rule.reaction * rate
        // 1. Реакция: нажали уже в новой фразе, а слышали прошлую.
        while canStepBack(), sentences[index].start > heard { index -= 1 }
        // 2. Самое начало фразы.
        let sentence = sentences[index]
        let into = (heard - sentence.start) / rate
        var limit = rule.head
        if let length = duration(of: index, in: sentences, rate: rate) { limit = min(limit, length * rule.headFraction) }
        guard into < limit, canStepBack() else { return Pick(index: index, back: current - index) }
        index -= 1
        // 3. Короткая фраза перед ней — ещё шаг.
        if let length = duration(of: index, in: sentences, rate: rate), length < rule.short, canStepBack() { index -= 1 }
        return Pick(index: index, back: current - index)
    }

    /// Сколько секунд звучит предложение: до конца, а без конца — до начала следующего.
    static func duration(of index: Int, in sentences: [MomentSentence], rate: Double) -> Double? {
        let sentence = sentences[index]
        let end = sentence.end ?? (index + 1 < sentences.count ? sentences[index + 1].start : nil)
        return end.map { max($0 - sentence.start, 0) / rate }
    }

    /// Аудиокнига без текста: время закладки — на `audioLead` секунд раньше нажатия,
    /// но не раньше начала главы.
    public static func audioTime(_ time: Double, rate: Double = 1, chapterStart: Double, rule: MomentRule = .standard) -> Double {
        max(chapterStart, 0, time - rule.audioLead * max(rate, 0.1))
    }

    // MARK: - Окна

    /// Окно карты «читать и слушать» вокруг времени: несколько предложений до звучащего
    /// и оно само. nil — время до первого предложения карты.
    public static func window(_ map: AudioSyncMap, at seconds: Double, rule: MomentRule = .standard)
        -> (sentences: [MomentSentence], current: Int, mapIndices: [Int])? {
        guard let found = map.sentenceIndex(at: seconds) else { return nil }
        let first = max(0, found - rule.maxBack - 1)
        let indices = Array(first...found)
        let sentences = indices.map { index in
            let s = map.sentences[index]
            return MomentSentence(spine: s.spine, offset: s.offset, length: s.length, start: s.start, end: s.end)
        }
        return (sentences, sentences.count - 1, indices)
    }
}

/// Что прозвучало голосом недавно: начало каждого предложения по часам — у чтения
/// вслух нет шкалы времени, и откат считается по ней (ADR-117).
public struct SpokenHistory: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var spine: Int
        public var offset: Int
        public var length: Int
        public var text: String
        public var startedAt: Date

        public init(spine: Int, offset: Int, length: Int, text: String, startedAt: Date) {
            self.spine = spine
            self.offset = offset
            self.length = length
            self.text = text
            self.startedAt = startedAt
        }
    }

    public private(set) var entries: [Entry] = []
    /// Когда встали на паузу: на паузе отметка — о том, что звучало перед ней.
    public var pausedAt: Date?
    public static let capacity = 6

    public init() {}

    /// Новое предложение зазвучало. Повтор того же места (перечитали после перемотки) —
    /// заменяет прежнее: шкала идёт по времени, а не по тексту.
    public mutating func started(_ entry: Entry) {
        entries.removeAll { $0.spine == entry.spine && $0.offset == entry.offset }
        entries.append(entry)
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        pausedAt = nil
    }

    public mutating func reset() {
        entries.removeAll()
        pausedAt = nil
    }

    /// Предложения на шкале секунд: конец — начало следующего, у звучащего — неизвестен.
    /// Время нажатия на паузе — время паузы.
    public func timeline(at date: Date) -> (sentences: [MomentSentence], current: Int, time: Double)? {
        guard !entries.isEmpty else { return nil }
        let sentences = entries.indices.map { index -> MomentSentence in
            let entry = entries[index]
            let end = index + 1 < entries.count ? entries[index + 1].startedAt.timeIntervalSinceReferenceDate : nil
            return MomentSentence(spine: entry.spine, offset: entry.offset, length: entry.length,
                                  start: entry.startedAt.timeIntervalSinceReferenceDate, end: end)
        }
        let time = (pausedAt.map { min($0, date) } ?? date).timeIntervalSinceReferenceDate
        return (sentences, sentences.count - 1, time)
    }
}
