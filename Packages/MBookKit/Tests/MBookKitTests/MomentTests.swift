import Foundation
import MBookAudio
import MBookDomain
@testable import MBookExport
@testable import MBookLibrary
@testable import MBookReader
import MBookSearch
@testable import MBookSync
import MBookWatchLink
import Testing

/// «Отметить момент» (ADR-117): куда встаёт закладка, когда кончается диктовка,
/// как заметка ложится в закладку, хранится, сливается и уходит в экспорт.
@Suite("Отметить момент: место закладки")
struct MomentPlacementTests {
    /// s0 [0,4) · s1 [4,10) · s2 [10,11) короткая · s3 [11,20) · s4 [20,30).
    static let line: [MomentSentence] = [
        MomentSentence(spine: 0, offset: 0, length: 40, start: 0, end: 4),
        MomentSentence(spine: 0, offset: 40, length: 60, start: 4, end: 10),
        MomentSentence(spine: 0, offset: 100, length: 6, start: 10, end: 11),
        MomentSentence(spine: 0, offset: 106, length: 90, start: 11, end: 20),
        MomentSentence(spine: 0, offset: 196, length: 100, start: 20, end: 30),
    ]

    @Test("Середина фразы — звучащее предложение")
    func middleStaysOnCurrent() {
        let pick = MomentPlacement.pick(Self.line, current: 3, time: 15)
        #expect(pick == .init(index: 3, back: 0))
    }

    @Test("Реакция: нажали в начале новой фразы, а слышали прошлую")
    func reactionStepsBack() {
        // Секунда реакции: 11,5 − 1 = 10,5 — звучала s2.
        let pick = MomentPlacement.pick(Self.line, current: 3, time: 11.5)
        #expect(pick.index == 2)
        #expect(pick.back == 1)
    }

    @Test("Самое начало фразы — на предложение назад")
    func headOfPhraseStepsBack() {
        // 21,5 − 1 = 20,5: полсекунды s4, это меньше двух секунд «начала» — мысль о s3.
        let pick = MomentPlacement.pick(Self.line, current: 4, time: 21.5)
        #expect(pick == .init(index: 3, back: 1))
        // Через три секунды фразы — уже она.
        #expect(MomentPlacement.pick(Self.line, current: 4, time: 24).index == 4)
    }

    @Test("Перед короткой репликой — ещё шаг назад")
    func shortPhraseStepsTwice() {
        // 12,2 − 1 = 11,2: начало s3 → s2, а s2 короче полутора секунд → s1.
        let pick = MomentPlacement.pick(Self.line, current: 3, time: 12.2)
        #expect(pick == .init(index: 1, back: 2))
    }

    @Test("Не дальше двух предложений назад")
    func neverMoreThanMaxBack() {
        let shorts = [
            MomentSentence(spine: 0, offset: 0, length: 5, start: 0, end: 1),
            MomentSentence(spine: 0, offset: 5, length: 5, start: 1, end: 2),
            MomentSentence(spine: 0, offset: 10, length: 5, start: 2, end: 3),
            MomentSentence(spine: 0, offset: 15, length: 80, start: 3, end: 10),
        ]
        let pick = MomentPlacement.pick(shorts, current: 3, time: 3.2)
        #expect(pick == .init(index: 1, back: 2))
        let strict = MomentRule(maxBack: 1)
        #expect(MomentPlacement.pick(shorts, current: 3, time: 3.2, rule: strict) == .init(index: 2, back: 1))
    }

    @Test("В прошлую главу не уходит")
    func staysInChapter() {
        let chapters = [
            MomentSentence(spine: 0, offset: 500, length: 40, start: 0, end: 5),
            MomentSentence(spine: 1, offset: 0, length: 80, start: 5, end: 15),
        ]
        #expect(MomentPlacement.pick(chapters, current: 1, time: 5.5) == .init(index: 1, back: 0))
    }

    @Test("Скорость: шкала звука идёт быстрее, «начало фразы» — по часам")
    func rateScalesTimeline() {
        #expect(MomentPlacement.pick(Self.line, current: 4, time: 24, rate: 1).index == 4)
        // На 2×: 24 − 2 = 22, в s4 прошло 2 с звука = 1 с по часам — начало фразы.
        #expect(MomentPlacement.pick(Self.line, current: 4, time: 24, rate: 2) == .init(index: 3, back: 1))
    }

    @Test("Пустой список и номер за краем не падают")
    func degenerate() {
        #expect(MomentPlacement.pick([], current: 3, time: 1) == .init(index: 0, back: 0))
        #expect(MomentPlacement.pick(Self.line, current: 99, time: 29).index == 4)
    }

    @Test("Аудиокнига без текста: три секунды назад, не раньше начала главы")
    func audioTime() {
        #expect(MomentPlacement.audioTime(100, chapterStart: 0) == 97)
        #expect(MomentPlacement.audioTime(100, rate: 2, chapterStart: 0) == 94)
        #expect(MomentPlacement.audioTime(100, chapterStart: 99) == 99)
        #expect(MomentPlacement.audioTime(1, chapterStart: 0) == 0)
    }

    @Test("Окно карты «читать и слушать» — три предложения до звучащего")
    func windowFromMap() throws {
        let map = AudioSyncMap(textHash: "t", audioHash: "a", locale: "ru_RU", coverage: 1, sentences: Self.line.map {
            AudioSyncMap.Sentence(spine: $0.spine, offset: $0.offset, length: $0.length, start: $0.start, end: $0.end ?? 0)
        })
        let window = try #require(MomentPlacement.window(map, at: 21))
        #expect(window.mapIndices == [1, 2, 3, 4])
        #expect(window.current == 3)
        #expect(window.sentences[window.current].offset == 196)
        let early = try #require(MomentPlacement.window(map, at: 0.5))
        #expect(early.mapIndices == [0])
        let late = AudioSyncMap(textHash: "t", audioHash: "a", locale: "ru_RU", coverage: 1,
                                sentences: [AudioSyncMap.Sentence(spine: 0, offset: 0, length: 5, start: 10, end: 12)])
        #expect(MomentPlacement.window(late, at: 2) == nil, "до первого предложения карты места нет")
    }
}

@Suite("Отметить момент: история чтения вслух")
struct SpokenHistoryTests {
    static let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)

    static func entry(_ offset: Int, _ seconds: Double) -> SpokenHistory.Entry {
        SpokenHistory.Entry(spine: 2, offset: offset, length: 30, text: "Фраза \(offset).", startedAt: t0 + seconds)
    }

    @Test("Шкала: конец — начало следующего, у звучащего — нет")
    func timeline() throws {
        var history = SpokenHistory()
        history.started(Self.entry(0, 0))
        history.started(Self.entry(30, 3))
        history.started(Self.entry(60, 5))
        let line = try #require(history.timeline(at: Self.t0 + 5.5))
        #expect(line.sentences.count == 3)
        #expect(line.current == 2)
        #expect(line.sentences[0].end == line.sentences[1].start)
        #expect(line.sentences[2].end == nil)
        #expect(line.time == (Self.t0 + 5.5).timeIntervalSinceReferenceDate)
    }

    @Test("На паузе отметка — о том, что звучало перед ней")
    func pauseFreezesTime() throws {
        var history = SpokenHistory()
        history.started(Self.entry(0, 0))
        history.started(Self.entry(30, 4))
        history.pausedAt = Self.t0 + 4.5
        let line = try #require(history.timeline(at: Self.t0 + 300))
        #expect(line.time == (Self.t0 + 4.5).timeIntervalSinceReferenceDate)
        // Полсекунды новой фразы и секунда реакции — прошлая фраза.
        let pick = MomentPlacement.pick(line.sentences, current: line.current, time: line.time)
        #expect(history.entries[pick.index].offset == 0)
        history.started(Self.entry(60, 400))
        #expect(history.pausedAt == nil, "заговорили — пауза кончилась")
    }

    @Test("Повтор места заменяет прежнее, хранится шесть последних")
    func capacityAndRepeats() {
        var history = SpokenHistory()
        for index in 0..<8 { history.started(Self.entry(index * 30, Double(index))) }
        #expect(history.entries.count == SpokenHistory.capacity)
        #expect(history.entries.first?.offset == 60)
        history.started(Self.entry(210, 20))
        #expect(history.entries.count == SpokenHistory.capacity)
        #expect(history.entries.last?.startedAt == Self.t0 + 20)
        history.reset()
        #expect(history.timeline(at: Self.t0) == nil)
    }
}

@Suite("Отметить момент: конец диктовки")
struct DictationEndpointerTests {
    /// Уровни по 0,1 с; первое решение «хватит» — момент и причина.
    static func run(_ endpointer: inout DictationEndpointer, until end: Double, level: (Double) -> Double,
                    text: (Double) -> Bool = { _ in false }) -> (time: Double, reason: DictationEndpointer.Reason)? {
        var step = 0
        while Double(step) * 0.1 <= end {
            let time = Double(step) * 0.1
            if text(time) { endpointer.noteText(at: time) }
            if case .finish(let reason) = endpointer.feed(level: level(time), at: time) { return (time, reason) }
            step += 1
        }
        return nil
    }

    @Test("Сказали и замолчали — конец через две секунды тишины")
    func silenceAfterSpeech() throws {
        var endpointer = DictationEndpointer()
        let result = try #require(Self.run(&endpointer, until: 20) { $0 >= 0.5 && $0 < 2 ? -20 : -60 })
        #expect(result.reason == .silence)
        #expect(abs(result.time - 3.9) < 0.25)
        #expect(endpointer.heardSpeech)
    }

    @Test("Ничего не сказали — конец через семь секунд, без заметки")
    func noSpeech() throws {
        var endpointer = DictationEndpointer()
        let result = try #require(Self.run(&endpointer, until: 20) { _ in -60 })
        #expect(result.reason == .noSpeech)
        #expect(abs(result.time - 7) < 0.05)
    }

    @Test("Стук короче четверти секунды — не речь")
    func clickIsNotSpeech() throws {
        var endpointer = DictationEndpointer()
        let result = try #require(Self.run(&endpointer, until: 20) { abs($0 - 1) < 0.05 ? -5 : -60 })
        #expect(result.reason == .noSpeech)
    }

    @Test("Ровный шум улицы — пол, голос над ним — речь")
    func noiseFloor() throws {
        var endpointer = DictationEndpointer()
        // Шум −30 дБ сам по себе речью не считается…
        var quiet = endpointer
        #expect(try #require(Self.run(&quiet, until: 20) { _ in -30 }).reason == .noSpeech)
        // …а голос на 20 дБ громче — да, и тишина после него — снова шум.
        let result = try #require(Self.run(&endpointer, until: 20) { $0 >= 1 && $0 < 3 ? -10 : -30 })
        #expect(result.reason == .silence)
        #expect(abs(result.time - 4.9) < 0.25)
        #expect(try #require(endpointer.floor) < -25)
    }

    @Test("Новые слова распознавателя — тоже речь: в шуме конец находит текст")
    func textKeepsAlive() throws {
        var endpointer = DictationEndpointer()
        // Уровень не меняется, а слова идут до пятой секунды.
        let result = try #require(Self.run(&endpointer, until: 30, level: { _ in -40 }, text: { $0 > 0.95 && $0 < 5.05 && Int(($0 * 10).rounded()) % 5 == 0 }))
        #expect(result.reason == .silence)
        #expect(abs(result.time - 7) < 0.25)
    }

    @Test("Говорят без конца — предел минута")
    func limit() throws {
        var endpointer = DictationEndpointer()
        let result = try #require(Self.run(&endpointer, until: 90, level: { _ in -15 }, text: { Int(($0 * 10).rounded()) % 10 == 0 }))
        #expect(result.reason == .limit)
        #expect(abs(result.time - 60) < 0.05)
    }

    @Test("Решение по таймеру без новых уровней")
    func decideWithoutLevels() {
        let endpointer = DictationEndpointer()
        #expect(endpointer.decide(at: 1) == .keepGoing)
        #expect(endpointer.decide(at: 7) == .finish(.noSpeech))
        #expect(endpointer.decide(at: 61) == .finish(.limit))
    }

    @Test("Уровень: дБ полной шкалы и индикатор")
    func levels() {
        #expect(DictationLevel.decibels([Float]()) == -100)
        #expect(DictationLevel.decibels([0, 0, 0]) == -100)
        #expect(abs(DictationLevel.decibels([1, -1, 1, -1])) < 0.001)
        #expect(abs(DictationLevel.decibels([0.1, -0.1, 0.1]) + 20) < 0.001)
        #expect(DictationLevel.meter(-60) == 0)
        #expect(DictationLevel.meter(-90) == 0)
        #expect(DictationLevel.meter(0) == 1)
        #expect(DictationLevel.meter(-30) == 0.5)
    }
}

@Suite("Отметить момент: сигналы")
struct MomentToneTests {
    @Test("WAV: заголовок, длина, пауза — тишина, громкость в пределах")
    func wav() {
        let notes: [(frequency: Double, seconds: Double)] = [(440, 0.1), (0, 0.05)]
        let data = MomentTone.wav(notes: notes, sampleRate: 8000, volume: 0.5)
        let bytes = [UInt8](data)
        #expect(String(decoding: bytes[0..<4], as: UTF8.self) == "RIFF")
        #expect(String(decoding: bytes[8..<12], as: UTF8.self) == "WAVE")
        #expect(String(decoding: bytes[36..<40], as: UTF8.self) == "data")
        func u32(_ at: Int) -> UInt32 { bytes[at..<at + 4].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) } }
        let samples = 800 + 400
        #expect(u32(40) == UInt32(samples * 2))
        #expect(u32(4) == UInt32(36 + samples * 2))
        #expect(u32(24) == 8000)
        #expect(data.count == 44 + samples * 2)
        let values = stride(from: 44, to: bytes.count, by: 2).map { Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8) }
        #expect(values.suffix(400).allSatisfy { $0 == 0 })
        #expect(values.map { abs(Int($0)) }.max()! <= Int(Double(Int16.max) * 0.5) + 1)
        #expect(values.first == 0, "край ноты — плавно, без щелчка")
    }

    @Test("Сигналы разные и короткие")
    func tones() {
        #expect(MomentTone.start.wav != MomentTone.done.wav)
        #expect(MomentTone.failed.duration < 0.5)
        #expect(MomentTone.start.duration < 0.5)
    }
}

@Suite("Отметить момент: заметка к закладке")
struct MomentNotesTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func text(_ offset: Int, spine: Int = 1) -> Bookmark {
        Bookmark(spineIndex: spine, characterOffset: offset, preview: "Фраза", createdAt: t0)
    }

    static func audio(_ ms: Int, chapter: Int = 2) -> Bookmark {
        Bookmark(spineIndex: chapter, characterOffset: ms, elementID: ReadingLocator.audioMarker, preview: "Глава · 0:01", createdAt: t0)
    }

    @Test("То же предложение и та же глава в пределах пяти секунд — то же место")
    func existing() {
        let notes = BookAnnotations(bookmarks: [Self.text(120), Self.audio(60_000)])
        #expect(MomentNotes.existing(Self.text(120), in: notes) == 0)
        #expect(MomentNotes.existing(Self.text(121), in: notes) == nil)
        #expect(MomentNotes.existing(Self.text(120, spine: 2), in: notes) == nil)
        #expect(MomentNotes.existing(Self.audio(64_000), in: notes) == 1)
        #expect(MomentNotes.existing(Self.audio(66_000), in: notes) == nil)
        #expect(MomentNotes.existing(Self.audio(60_000, chapter: 3), in: notes) == nil)
        // Знак 120 главы 1 и 120 мс главы 1 — разные вещи.
        #expect(MomentNotes.existing(Self.audio(120, chapter: 1), in: notes) == nil)
    }

    @Test("Вставка: новое — в конец, второй раз — то же место без дубля")
    func insert() {
        var notes = BookAnnotations()
        let first = Self.text(10)
        notes.deleted[first.id] = Self.t0
        #expect(MomentNotes.insert(first, into: &notes).id == first.id)
        #expect(notes.deleted[first.id] == nil)
        let again = MomentNotes.insert(Self.text(10), into: &notes)
        #expect(again.id == first.id)
        #expect(notes.bookmarks.count == 1)
    }

    @Test("Надиктованное — с новой строки, пустое и повтор не дописываются")
    func appending() {
        #expect(MomentNotes.appending("  Привет ", to: nil) == "Привет")
        #expect(MomentNotes.appending(" ", to: nil) == nil)
        #expect(MomentNotes.appending(" ", to: "Было") == "Было")
        #expect(MomentNotes.appending("Вторая", to: "Первая") == "Первая\nВторая")
        #expect(MomentNotes.appending("привет", to: "Первая\nПривет") == "Первая\nПривет")
    }

    @Test("Голос к закладке: текст, длительность, записи, дата правки")
    func attach() {
        var bookmark = Self.text(10)
        MomentNotes.attach(text: "", voice: VoiceNote(seconds: 3), to: &bookmark, at: Self.t0 + 10)
        #expect(bookmark.voice == nil && bookmark.modifiedAt == nil, "ничего не сказали — закладка как была")
        MomentNotes.attach(text: "Мысль", voice: VoiceNote(seconds: 4, locale: "ru-RU", recordings: ["a.m4a"]), to: &bookmark, at: Self.t0 + 10)
        MomentNotes.attach(text: "Ещё", voice: VoiceNote(seconds: 2.5, locale: "ru-RU", recordings: ["b.m4a"]), to: &bookmark, at: Self.t0 + 20)
        #expect(bookmark.note == "Мысль\nЕщё")
        #expect(bookmark.voice?.seconds == 6.5)
        #expect(bookmark.voice?.recordings == ["a.m4a", "b.m4a"])
        #expect(bookmark.modifiedAt == Self.t0 + 20)
        // Готовый текст из «Команд» — заметка без пометки «голосом».
        var typed = Self.text(30)
        MomentNotes.attach(text: "Из Команд", voice: nil, to: &typed)
        #expect(typed.note == "Из Команд")
        #expect(typed.voice == nil)
        // Запись без распознанного текста — тоже заметка голосом.
        var silent = Self.text(40)
        MomentNotes.attach(text: "", voice: VoiceNote(seconds: 5, recordings: ["c.m4a"]), to: &silent)
        #expect(silent.voice?.recordings == ["c.m4a"])
        #expect(silent.note == nil)
    }

    @Test("Подпись закладки аудиокниги")
    func audioPreview() {
        #expect(MomentNotes.audioPreview(chapter: "Глава 3", secondsInChapter: 245.9) == "Глава 3 · 4:05")
        #expect(MomentNotes.audioPreview(chapter: "  ", secondsInChapter: 3723) == "1:02:03")
        #expect(MomentNotes.clock(-3) == "0:00")
    }

    @Test("Текст предложения для подписи: пробелы, мягкие переносы, края")
    @MainActor
    func sentenceText() {
        let chapter = "Начало. Он   ска\u{00AD}зал:\n«Да».  Конец."
        let offset = (chapter as NSString).range(of: "Он").location
        let length = (chapter as NSString).range(of: "Конец").location - offset
        #expect(MomentCenter.sentence(in: chapter, offset: offset, length: length) == "Он сказал: «Да».")
        #expect(MomentCenter.sentence(in: chapter, offset: 999, length: 5) == nil)
        #expect(MomentCenter.sentence(in: "   ", offset: 0, length: 3) == nil)
        let long = String(repeating: "слово ", count: 60)
        #expect(MomentCenter.sentence(in: long, offset: 0, length: (long as NSString).length)!.count <= 161)
    }

    @Test("Пустой список записей — nil, вторая диктовка складывается")
    func voiceNote() {
        #expect(VoiceNote(seconds: 1, recordings: []).recordings == nil)
        let sum = VoiceNote(seconds: 1, locale: "ru-RU").adding(VoiceNote(seconds: 2, locale: "en-US", recordings: ["x.m4a"]))
        #expect(sum == VoiceNote(seconds: 3, locale: "en-US", recordings: ["x.m4a"]))
    }
}

@Suite("Отметить момент: формат и совместимость")
struct MomentFormatTests {
    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    /// Закладка, как её знает версия до ADR-117.
    struct OldBookmark: Codable {
        let id: UUID
        let spineIndex: Int
        let characterOffset: Int
        let elementID: String?
        let preview: String
        var note: String?
        let createdAt: Date
        var modifiedAt: Date?
    }

    static let voicedID = UUID()

    static func voiced() -> Bookmark {
        var bookmark = Bookmark(id: voicedID, spineIndex: 1, characterOffset: 50, preview: "Фраза", note: "Мысль", createdAt: t0)
        bookmark.voice = VoiceNote(seconds: 4.2, locale: "ru-RU", recordings: ["a.m4a"])
        bookmark.modifiedAt = t0 + 5
        return bookmark
    }

    @Test("Старый файл читается, обычная закладка пишется без поля голоса")
    func oldFilesAndPlainBookmarks() throws {
        let plain = Bookmark(spineIndex: 0, characterOffset: 1, preview: "Начало", createdAt: Self.t0)
        let data = try JSONEncoder().encode(plain)
        #expect(!String(decoding: data, as: UTF8.self).contains("voice"))
        let old = try JSONEncoder().encode(OldBookmark(id: UUID(), spineIndex: 0, characterOffset: 3, elementID: nil,
                                                       preview: "x", note: "n", createdAt: Self.t0, modifiedAt: nil))
        let read = try JSONDecoder().decode(Bookmark.self, from: old)
        #expect(read.voice == nil)
        #expect(read.note == "n")
    }

    @Test("Новый файл: голос туда и обратно; старая версия его читает, пропуская поле")
    func voiceRoundTrip() throws {
        let data = try JSONEncoder().encode(Self.voiced())
        #expect(try JSONDecoder().decode(Bookmark.self, from: data) == Self.voiced())
        let old = try JSONDecoder().decode(OldBookmark.self, from: data)
        #expect(old.note == "Мысль")
        let annotations = try JSONEncoder().encode(BookAnnotations(bookmarks: [Self.voiced()]))
        #expect(try JSONDecoder().decode(BookAnnotations.self, from: annotations).bookmarks.first?.voice?.seconds == 4.2)
    }

    @Test("Слияние: копия с голосом не проигрывает переписанной старой версией — в любом порядке")
    func mergeKeepsVoice() {
        let voiced = Self.voiced()
        var stripped = voiced
        stripped.voice = nil
        let a = BookAnnotations(bookmarks: [voiced]), b = BookAnnotations(bookmarks: [stripped])
        #expect(BookAnnotations.merged(a, b).bookmarks.first?.voice != nil)
        #expect(BookAnnotations.merged(b, a).bookmarks.first?.voice != nil)
        // Свежая правка заметки на старой версии побеждает — текст новее, пометка теряется.
        var edited = stripped
        edited.note = "Правка"
        edited.modifiedAt = Self.t0 + 60
        let merged = BookAnnotations.merged(a, BookAnnotations(bookmarks: [edited])).bookmarks.first
        #expect(merged?.note == "Правка")
        #expect(merged?.voice == nil)
    }

    @Test("Перенос закладки сохраняет голос; к чужой книге — без ссылок на записи")
    func relocation() {
        let moved = Self.voiced().relocated(spineIndex: 3, characterOffset: 7, elementID: nil)
        #expect(moved.voice == Self.voiced().voice)
        #expect(moved.note == "Мысль" && moved.modifiedAt == Self.t0 + 5)
        let copied = Self.voiced().relocated(id: UUID(), spineIndex: 3, characterOffset: 7, elementID: nil, voiceRecordings: false)
        #expect(copied.voice?.seconds == 4.2)
        #expect(copied.voice?.recordings == nil)
        #expect(copied.id != Self.voiced().id)
    }

    @Test("Markdown, Obsidian, отпечаток экспорта и поиск видят заметку голосом")
    func exportAndSearch() {
        let record = BookRecord(title: "Книга", authors: ["Автор"], format: .epub, fileName: "a.epub", fileSize: 1,
                                contentHash: "h", hasCover: false)
        let notes = BookAnnotations(bookmarks: [Self.voiced()])
        let markdown = AnnotationExporter.markdown(title: "Книга", authors: [], annotations: notes) { _ in "Глава" }
        #expect(markdown.contains("Мысль") && markdown.contains("· голосом"))
        let document = NotesDocument(record: record, annotations: notes, chapterTitles: [1: "Первая"])
        let obsidian = ObsidianExporter.markdown(document)
        #expect(obsidian.contains("- **Первая** — Фраза — _Мысль_ · голосом"))
        var plain = Self.voiced()
        plain.voice = nil
        #expect(NotesDocument(record: record, annotations: BookAnnotations(bookmarks: [plain]), chapterTitles: [:]).fingerprint
                != document.fingerprint)
        // Закладка аудиокниги: подпись и есть «глава · время» — без повтора главы.
        var audio = Bookmark(spineIndex: 0, characterOffset: 5000, elementID: ReadingLocator.audioMarker,
                             preview: "Пролог · 0:05", createdAt: Self.t0)
        audio.note = "Голос чтеца"
        let audioDocument = NotesDocument(record: record, annotations: BookAnnotations(bookmarks: [audio]), chapterTitles: [0: "Пролог"])
        #expect(ObsidianExporter.markdown(audioDocument).contains("- **Пролог · 0:05** — _Голос чтеца_"))
        #expect(NoteSearch.matches(LibraryQuery("мысль"), in: notes, bookID: UUID()).map(\.id) == [Self.voiced().id])
    }

    @Test("Часы: команда момента и снимок с новыми полями; старый снимок читается")
    func watchLink() throws {
        let message = try WatchMessage.command(.markMoment).encoded()
        #expect(WatchMessage.decode(message) == .command(.markMoment))
        let old = WatchSnapshot.Playback(kind: .audiobook, bookID: UUID(), title: "T", author: "A", isPlaying: true, asOf: Self.t0)
        let oldData = try JSONEncoder().encode(old)
        #expect(!String(decoding: oldData, as: UTF8.self).contains("canMarkMoment"))
        #expect(try JSONDecoder().decode(WatchSnapshot.Playback.self, from: oldData).canMarkMoment == nil)
        var fresh = old
        fresh.canMarkMoment = true
        fresh.dictating = true
        let back = try JSONDecoder().decode(WatchSnapshot.Playback.self, from: JSONEncoder().encode(fresh))
        #expect(back.canMarkMoment == true && back.dictating == true)
        #expect(fresh.differsNoticeably(from: old), "началась диктовка — часам новый снимок")
    }

    @Test("Резервная копия: счётчики голоса необязательны и видны в списке")
    func backupCounts() throws {
        let old = try JSONEncoder().encode(BackupManifest.Counts())
        #expect(!String(decoding: old, as: UTF8.self).contains("voice"))
        var counts = try JSONDecoder().decode(BackupManifest.Counts.self, from: old)
        #expect(counts.voiceNotes == nil)
        counts.bookmarks = 3
        counts.voiceNotes = 2
        counts.voiceRecordings = 1
        #expect(counts.lines.contains { $0.contains("голосом") && $0.contains("2") })
        #expect(counts.lines.contains { $0.contains("Записи голоса") })
    }
}

@Suite("Отметить момент: заметки книги и записи на диске")
struct MomentStorageTests {
    @Test("Отметка мимо читалки, голос, удаление с записями, место и копия")
    func storeRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("moments-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        guard case .imported(let book) = try await store.importBook(from: CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")) else {
            Issue.record("книга не импортировалась")
            return
        }
        let mark = Bookmark(spineIndex: 0, characterOffset: 12, preview: "Фраза")
        let stored = try await store.addMoment(mark, bookID: book.id)
        #expect(stored.id == mark.id)
        #expect(try await store.addMoment(Bookmark(spineIndex: 0, characterOffset: 12, preview: "Фраза"), bookID: book.id).id == mark.id,
                "то же место второй раз — та же закладка")

        let url = await store.newVoiceRecordingURL(bookID: book.id, bookmarkID: mark.id)
        #expect(url.path.contains("/voice-notes/"))
        try Data(repeating: 1, count: 4096).write(to: url)
        let voice = VoiceNote(seconds: 3, locale: "ru-RU", recordings: [url.lastPathComponent])
        let attached = try await store.attachVoice(text: "Заметка", voice: voice, bookmarkID: mark.id, bookID: book.id)
        #expect(attached?.note == "Заметка")
        #expect(await store.annotations(for: book.id).bookmarks.first?.voice == voice)
        let withVoice = try #require(attached)
        #expect(await store.voiceRecordings(of: withVoice, bookID: book.id) == [url])

        let usage = await store.storageUsage()
        #expect(usage.voiceNoteFiles == 1)
        #expect(usage.voiceNoteBytes > 0)

        // Запись — в плане резервной копии и в её счётчиках.
        let records = await store.books()
        let items = BackupPlan.items(root: store.directory, records: records, includesBooks: false)
        #expect(items.contains { $0.path.hasSuffix("/voice-notes/" + url.lastPathComponent) })
        let counts = await BackupWriter.counts(library: store, records: records, profile: nil, items: items)
        #expect(counts.voiceNotes == 1)
        #expect(counts.voiceRecordings == 1)

        // Слияние с копией: недостающие записи — по имени файла.
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data([1, 2]).write(to: other.appendingPathComponent("x.m4a"))
        try FileManager.default.copyItem(at: url, to: other.appendingPathComponent(url.lastPathComponent))
        #expect(await store.adoptVoiceRecordings(from: other, bookID: book.id) == 1)

        try await store.removeBookmark(mark.id, bookID: book.id)
        #expect(await store.annotations(for: book.id).bookmarks.isEmpty)
        #expect(await store.annotations(for: book.id).deleted[mark.id] != nil, "метка удаления — для синхронизации")
        #expect(!FileManager.default.fileExists(atPath: url.path), "запись ушла вместе с закладкой")

        await store.removeAllVoiceRecordings()
        #expect(await store.voiceRecordingUsage().files == 0)
    }
}
