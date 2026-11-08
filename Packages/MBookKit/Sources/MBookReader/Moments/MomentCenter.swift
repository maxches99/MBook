import Foundation
import MBookAudio
import MBookDomain
import MBookLibrary
import MBookTypeset
import Observation

/// Куда встанет отметка момента (ADR-117).
public struct MomentPlace: Sendable {
    public enum Kind: Equatable, Sendable {
        /// Предложение текста: глава и знак его начала.
        case text(spine: Int, offset: Int)
        /// Аудиокнига без текста: секунды от начала и глава.
        case audio(seconds: Double, chapter: Int)
    }

    public var bookID: UUID
    public var bookTitle: String
    public var chapterTitle: String?
    public var kind: Kind
    /// Текст предложения или «Глава 3 · 4:05».
    public var preview: String
    /// На сколько предложений откатились от звучавшего.
    public var steppedBack: Int
    public var store: LibraryStore

    public init(bookID: UUID, bookTitle: String, chapterTitle: String?, kind: Kind, preview: String, steppedBack: Int = 0,
                store: LibraryStore) {
        self.bookID = bookID
        self.bookTitle = bookTitle
        self.chapterTitle = chapterTitle
        self.kind = kind
        self.preview = preview
        self.steppedBack = steppedBack
        self.store = store
    }

    public func bookmark(at date: Date) -> Bookmark {
        switch kind {
        case .text(let spine, let offset):
            Bookmark(spineIndex: spine, characterOffset: offset, preview: preview, createdAt: date)
        case .audio(let seconds, let chapter):
            Bookmark(spineIndex: chapter, characterOffset: Int((max(seconds, 0) * 1000).rounded()),
                     elementID: ReadingLocator.audioMarker, preview: preview, createdAt: date)
        }
    }
}

/// Кто знает, куда ставить отметку: проигрыватель или «читать и слушать».
@MainActor
public protocol MomentPlaceProvider: AnyObject {
    func momentPlace(at date: Date) async -> MomentPlace?
}

/// Что звучит и умеет отметить момент: аудиокнига (в том числе внутри «читать и
/// слушать» и озвучки EPUB) и чтение вслух.
@MainActor
public protocol MomentHost: MomentPlaceProvider {
    var momentIsSounding: Bool { get }
    /// Язык книги — для заметки «на языке книги».
    var momentLanguage: String? { get }
    /// На время диктовки: пауза или тише.
    func momentHold(_ mode: MomentBookAudio)
    /// Диктовка кончилась: вернуть звук книги (сессию — до сигнала, громкость).
    func momentRestoreAudio()
    /// Продолжить, если стояли ради диктовки.
    func momentResume()
}

/// Итог отметки — для плашки, часов и Siri.
public struct MomentResult: Equatable, Sendable {
    public var bookID: UUID
    public var bookmarkID: UUID
    public var bookTitle: String
    public var chapterTitle: String?
    public var preview: String
    public var isAudio: Bool
    public var steppedBack: Int
    /// Надиктованное, если было.
    public var note: String?
    /// Почему без заметки (нет доступа к микрофону, нет распознавания) или почему без закладки.
    public var message: String?
    /// Закладки нет — нечего было отметить.
    public var failed: Bool
    public var at: Date

    static func failure(_ message: String, at date: Date = Date()) -> MomentResult {
        MomentResult(bookID: UUID(), bookmarkID: UUID(), bookTitle: "", chapterTitle: nil, preview: "", isAudio: false,
                     steppedBack: 0, note: nil, message: message, failed: true, at: date)
    }
}

/// «Отметить момент» (ADR-117): одно действие — закладка на звучащем предложении
/// (или на времени аудиокниги без текста), по настройке — диктовка заметки к ней.
/// Источники — пульт системы, часы, команда, кнопки и клавиши — зовут `mark`;
/// второй `mark` во время диктовки её кончает.
@MainActor
@Observable
public final class MomentCenter {
    public static let shared = MomentCenter()

    public enum Phase: Equatable, Sendable {
        case idle
        /// Закладка стоит, готовим микрофон и распознавание.
        case preparing
        case listening
        /// Записываем заметку.
        case saving
    }

    public private(set) var phase: Phase = .idle
    /// Распознанное на этот момент.
    public private(set) var transcript = ""
    /// Уровень микрофона, 0…1.
    public private(set) var level = 0.0
    /// Когда диктовка кончится по пределу длины.
    public private(set) var listeningEndsAt: Date?
    /// Последняя отметка — плашка «Закладка: …».
    public private(set) var last: MomentResult?
    /// Есть что отмечать: играет аудиокнига или голос.
    public private(set) var hasHost = false
    /// Заметки книг менялись мимо читалки — для списков закладок аудиокниги.
    public private(set) var revision = 0

    public var isDictating: Bool { phase != .idle }

    @ObservationIgnored private var readers: [WeakReader] = []
    @ObservationIgnored private var recorder: VoiceMomentRecorder?
    @ObservationIgnored private var dictation: Task<Void, Never>?
    @ObservationIgnored private var cancelled = false
    @ObservationIgnored private let tones = MomentTonePlayer()
    /// Текст глав книг без открытой читалки (аудиокнига, связанная с текстом).
    @ObservationIgnored private var texts: (bookID: UUID, search: BookSearchService)?

    public init() {}

    private struct WeakReader {
        weak var model: ReaderViewModel?
    }

    // MARK: - Отметить

    /// Отметить момент. Идёт диктовка — кончить её (второе нажатие). `note` — готовый
    /// текст заметки (из «Команд»): тогда без диктовки. `dictate` — мимо настройки.
    @discardableResult
    public func mark(source: MomentSource, note: String? = nil, dictate: Bool? = nil) async -> MomentResult {
        if phase == .listening || phase == .preparing {
            finishDictation()
            return last ?? .failure(String(localized: "Заметка записывается"))
        }
        guard phase == .idle else { return last ?? .failure(String(localized: "Заметка записывается")) }
        guard let host = PlaybackCenter.shared.current as? MomentHost else {
            let result = MomentResult.failure(String(localized: "Сейчас ничего не звучит: отметить момент можно, пока играет аудиокнига или чтение вслух."))
            last = result
            return result
        }
        let now = Date()
        guard let place = await host.momentPlace(at: now), let bookmark = await save(place, at: now) else {
            let result = MomentResult.failure(String(localized: "Не получилось поставить закладку."))
            last = result
            return result
        }
        var result = MomentResult(
            bookID: place.bookID, bookmarkID: bookmark.id, bookTitle: place.bookTitle, chapterTitle: place.chapterTitle,
            preview: bookmark.preview, isAudio: bookmark.isAudio, steppedBack: place.steppedBack, note: nil, message: nil,
            failed: false, at: now
        )
        if let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            _ = await attach(text: note, voice: nil, bookmarkID: bookmark.id, place: place)
            result.note = note
        } else if dictate ?? (MomentSettings.after == .dictate) {
            startDictation(result: result, place: place, host: host, source: source)
        }
        last = result
        PlaybackCenter.shared.notify()
        return result
    }

    /// Кончить диктовку сейчас — заметка сохранится. Микрофон ещё не включился —
    /// значит, заметка не нужна: остаётся закладка.
    public func finishDictation() {
        if let recorder {
            recorder.requestStop()
        } else if phase == .preparing {
            cancelled = true
        }
    }

    /// Отменить диктовку: закладка остаётся, заметки нет.
    public func cancelDictation() {
        guard phase != .idle else { return }
        cancelled = true
        recorder?.requestStop()
    }

    /// Плашку прочли — убрать.
    public func dismissLast() { last = nil }

    // MARK: - Диктовка

    private func startDictation(result: MomentResult, place: MomentPlace, host: MomentHost, source: MomentSource) {
        phase = .preparing
        transcript = ""
        level = 0
        cancelled = false
        dictation = Task { [weak self] in
            await self?.runDictation(result: result, place: place, host: host, source: source)
        }
    }

    private func runDictation(result: MomentResult, place: MomentPlace, host: MomentHost, source: MomentSource) async {
        defer {
            phase = .idle
            recorder = nil
            listeningEndsAt = nil
            level = 0
            PlaybackCenter.shared.notify()
        }
        var result = result
        switch await VoiceMomentRecorder.microphoneAccess() {
        case .granted: break
        case .denied:
            return finishWithout(&result, String(localized: "Нет доступа к микрофону — закладка поставлена без заметки. Доступ можно дать в Настройках → Конфиденциальность → Микрофон."))
        case .needsApp:
            return finishWithout(&result, String(localized: "Закладка поставлена. Чтобы надиктовать заметку, один раз откройте MBook и разрешите микрофон."))
        }
        guard let recognizer = await VoiceMomentRecorder.recognizer(language: MomentSettings.recognitionLanguage(book: host.momentLanguage)) else {
            return finishWithout(&result, String(localized: "Распознавание речи на устройстве для этого языка не готово — закладка поставлена без заметки. Подготовить его можно в настройках «Отметить момент»."))
        }
        guard !cancelled else { return finishWithout(&result, nil) }

        let wasSounding = host.momentIsSounding
        let mode = MomentSettings.bookAudio
        host.momentHold(mode)
        // Siri договаривает ответ — не записывать её голос.
        if source == .intent { try? await Task.sleep(for: .seconds(1.5)) }
        guard !cancelled else {
            host.momentRestoreAudio()
            if wasSounding { host.momentResume() }
            return finishWithout(&result, nil)
        }

        let recorder = VoiceMomentRecorder()
        self.recorder = recorder
        recorder.onUpdate = { [weak self, weak recorder] in
            guard let self, let recorder else { return }
            self.transcript = recorder.text
            self.level = recorder.level
        }
        let url = MomentSettings.keepsRecording
            ? await place.store.newVoiceRecordingURL(bookID: place.bookID, bookmarkID: result.bookmarkID) : nil
        do {
            try VoiceMomentRecorder.activateAudio()
            await tones.play(.start)
            try await recorder.start(engine: recognizer.engine, locale: recognizer.locale, recordTo: url)
        } catch {
            recorder.cancel()
            host.momentRestoreAudio()
            await tones.play(.failed)
            if wasSounding { host.momentResume() }
            return finishWithout(&result, String(localized: "Микрофон не включился: \(error.localizedDescription). Закладка поставлена без заметки."))
        }
        phase = .listening
        listeningEndsAt = Date().addingTimeInterval(recorder.endpointerLimit)
        PlaybackCenter.shared.notify()
        while !recorder.isFinished, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
            recorder.check()
        }
        phase = .saving
        let output: VoiceMomentRecorder.Output
        if cancelled {
            recorder.cancel()
            output = .init(text: "", seconds: 0, recording: nil)
        } else {
            output = await recorder.finish()
        }
        host.momentRestoreAudio()
        let nothing = output.text.isEmpty && output.recording == nil
        await tones.play(cancelled || nothing ? .failed : .done)
        if wasSounding { host.momentResume() }
        guard !cancelled else { return finishWithout(&result, nil) }
        guard !nothing else {
            return finishWithout(&result, String(localized: "Заметку не расслышали — осталась закладка."))
        }
        let voice = VoiceNote(seconds: (output.seconds * 10).rounded() / 10, locale: recognizer.locale.identifier,
                              recordings: output.recording.map { [$0.lastPathComponent] })
        _ = await attach(text: output.text, voice: voice, bookmarkID: result.bookmarkID, place: place)
        result.note = output.text.isEmpty ? nil : output.text
        if output.text.isEmpty { result.message = String(localized: "Речь не распознана — запись сохранена у закладки.") }
        last = result
    }

    private func finishWithout(_ result: inout MomentResult, _ message: String?) {
        result.message = message
        last = result
    }

    // MARK: - Запись в заметки

    /// Читалка книги открыта — через неё: её заметки в памяти, и запись мимо неё
    /// затёрлась бы её следующим сохранением.
    func register(_ reader: ReaderViewModel) {
        readers.removeAll { $0.model == nil || $0.model === reader }
        readers.append(WeakReader(model: reader))
    }

    func reader(for bookID: UUID) -> ReaderViewModel? {
        readers.lazy.compactMap(\.model).first { $0.record.id == bookID }
    }

    private func save(_ place: MomentPlace, at date: Date) async -> Bookmark? {
        let bookmark = place.bookmark(at: date)
        if let reader = reader(for: place.bookID) {
            revision += 1
            return reader.addMoment(bookmark)
        }
        guard let stored = try? await place.store.addMoment(bookmark, bookID: place.bookID) else { return nil }
        announce(place)
        return stored
    }

    /// Текст — к заметке закладки; `voice: nil` — готовый текст из «Команд», не голос.
    private func attach(text: String, voice: VoiceNote?, bookmarkID: UUID, place: MomentPlace) async -> Bookmark? {
        if let reader = reader(for: place.bookID) {
            revision += 1
            return reader.attachVoice(text: text, voice: voice, toBookmark: bookmarkID)
        }
        let stored = try? await place.store.attachVoice(text: text, voice: voice, bookmarkID: bookmarkID, bookID: place.bookID)
        announce(place)
        return stored ?? nil
    }

    /// Поправить заметку к закладке из списка закладок аудиокниги (распознанное не так).
    public func setNote(_ note: String?, bookmarkID: UUID, bookID: UUID, store: LibraryStore, isText: Bool) async {
        if let reader = reader(for: bookID) {
            reader.setNote(note, for: bookmarkID)
            revision += 1
        } else {
            try? await store.setBookmarkNote(note, id: bookmarkID, bookID: bookID)
            revision += 1
            if isText { NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil, userInfo: ["bookID": bookID]) }
        }
    }

    /// Удалить закладку из списка закладок аудиокниги: книга открыта в читалке — через
    /// неё, иначе — в заметках книги, с записями голоса.
    public func removeBookmark(_ id: UUID, bookID: UUID, store: LibraryStore, isText: Bool) async {
        if let reader = reader(for: bookID) {
            reader.deleteBookmark(id)
            revision += 1
        } else {
            try? await store.removeBookmark(id, bookID: bookID)
            revision += 1
            if isText { NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil, userInfo: ["bookID": bookID]) }
        }
    }

    /// Заметки книги поменялись мимо читалки: списки перечитывают (`revision` растёт при
    /// любой записи отметки). Открытая читалка
    /// текста сливает их по `.syncDidUpdateBook`; аудиокниге это уведомление не шлём —
    /// её проигрыватель по нему перечитывает место и перематывал бы звук.
    private func announce(_ place: MomentPlace) {
        revision += 1
        if case .text = place.kind {
            NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil, userInfo: ["bookID": place.bookID])
        }
    }

    /// Проигрыватель начал или перестал играть.
    func playbackChanged() {
        hasHost = PlaybackCenter.shared.current is MomentHost
    }

    // MARK: - Подготовка (настройки)

    /// Готова ли диктовка без сети и без вопросов: микрофон разрешён, распознавание
    /// языка заметок на устройстве.
    public func dictationReady() async -> Bool {
        guard await VoiceMomentRecorder.microphoneAccess(asking: false) == .granted else { return false }
        return await VoiceMomentRecorder.recognizer(language: MomentSettings.recognitionLanguage(book: nil)) != nil
    }

    /// Подготовить диктовку заранее, из настроек: спросить микрофон и поставить модель
    /// распознавания языка заметок (её скачивает система, один раз). Звучит книга и
    /// заметки — на языке книги — и для её языка. Возвращает, что вышло.
    public func prepareDictation(progress: @escaping @Sendable (Double) -> Void) async -> String {
        switch await VoiceMomentRecorder.microphoneAccess() {
        case .granted: break
        case .denied, .needsApp:
            return String(localized: "Нет доступа к микрофону. Разрешить его можно в Настройках → Конфиденциальность → Микрофон; без него отметка ставит только закладку.")
        }
        var languages = [MomentSettings.recognitionLanguage(book: nil)]
        if MomentSettings.language == .book, let book = (PlaybackCenter.shared.current as? MomentHost)?.momentLanguage {
            languages.append(book)
        }
        var ready: [String] = []
        for language in languages {
            guard case .available(let engine, let identifier) = await SpeechRecognizer.support(language: language) else { continue }
            let locale = Locale(identifier: identifier)
            let preferred = SpeechRecognizer(engine: engine, locale: locale)
            if await !preferred.isReady() {
                try? await preferred.prepare(progress: progress)
            }
            if await VoiceMomentRecorder.recognizer(language: language) == nil, engine != .legacy {
                try? await SpeechRecognizer(engine: .legacy, locale: locale).prepare(progress: progress)
            }
            if await VoiceMomentRecorder.recognizer(language: language) != nil {
                ready.append(Locale.current.localizedString(forIdentifier: identifier) ?? identifier)
            }
        }
        guard !ready.isEmpty else {
            return String(localized: "Распознавание речи на устройстве для этого языка недоступно — отметка будет ставить только закладку.")
        }
        return String(localized: "Готово: заметки распознаются на устройстве, без сети (\(ready.joined(separator: ", "))).")
    }

    // MARK: - Текст предложений

    /// Текст предложения книги для подписи закладки: из открытой читалки или из книги,
    /// открытой один раз (аудиокнига с картой синхронизации без читалки на экране).
    func sentenceText(record: BookRecord, store: LibraryStore, spine: Int, offset: Int, length: Int) async -> String? {
        let search: BookSearchService
        if let reader = reader(for: record.id) {
            search = reader.search
        } else if let texts, texts.bookID == record.id {
            search = texts.search
        } else {
            guard let document = try? await store.open(record) else { return nil }
            search = BookSearchService(document: document, settings: ReaderSettings())
            texts = (record.id, search)
        }
        return Self.sentence(in: await search.chapterText(at: spine), offset: offset, length: length)
    }

    /// Кусок текста главы — подпись закладки: без лишних пробелов, не длиннее 160 знаков.
    public static func sentence(in chapter: String, offset: Int, length: Int) -> String? {
        let text = chapter as NSString
        let start = min(max(offset, 0), text.length)
        let range = NSRange(location: start, length: min(max(length, 0), text.length - start))
        guard range.length > 0 else { return nil }
        let raw = text.substring(with: range).replacingOccurrences(of: "\u{00AD}", with: "")
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return ReaderViewModel.preview(collapsed, limit: 160)
    }
}

extension VoiceMomentRecorder {
    /// Предел длины — для обратного отсчёта на экране.
    var endpointerLimit: Double { DictationEndpointer.Rule.standard.maxDuration }
}
