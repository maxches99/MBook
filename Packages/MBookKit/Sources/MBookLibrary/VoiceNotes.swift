import Foundation
import MBookAudio
import MBookDomain

/// «Отметить момент» (ADR-117): закладка, поставленная на слух, и заметка к ней
/// голосом. Здесь — чистая логика: куда встаёт отметка и как к ней дописывается
/// надиктованное.
public enum MomentNotes {
    /// Отметка аудиокниги ближе стольких миллисекунд к прежней — то же место.
    public static let audioSameMilliseconds = 5000

    /// Закладка на том же месте уже есть: то же предложение текста (тот же знак
    /// начала) или та же глава аудиокниги в пределах пяти секунд. Второй раз то же
    /// место не отмечаем — дописываем к нему.
    public static func existing(_ bookmark: Bookmark, in annotations: BookAnnotations) -> Int? {
        annotations.bookmarks.lastIndex { other in
            guard other.spineIndex == bookmark.spineIndex, other.isAudio == bookmark.isAudio else { return false }
            if bookmark.isAudio { return abs(other.characterOffset - bookmark.characterOffset) <= audioSameMilliseconds }
            return other.characterOffset == bookmark.characterOffset
        }
    }

    /// Вставить отметку: новая — в конец; на том же месте — та, что уже была.
    /// Возвращает закладку, к которой потом допишется голос.
    @discardableResult
    public static func insert(_ bookmark: Bookmark, into annotations: inout BookAnnotations) -> Bookmark {
        if let index = existing(bookmark, in: annotations) { return annotations.bookmarks[index] }
        annotations.bookmarks.append(bookmark)
        annotations.deleted[bookmark.id] = nil
        return bookmark
    }

    /// Надиктованное — к заметке: пустое не добавляем, тот же текст второй раз не
    /// дописываем, новое — с новой строки после прежней заметки.
    public static func appending(_ text: String, to note: String?) -> String? {
        let added = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let old = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !added.isEmpty else { return old.isEmpty ? nil : note }
        if old.isEmpty { return added }
        let lines = old.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        if lines.contains(added.lowercased()) { return note }
        return old + "\n" + added
    }

    /// Голос к закладке: текст — в заметку, длительность и записи — в `voice`, дата
    /// правки — чтобы заметка ушла на другие устройства. Без текста и без записи
    /// (ничего не сказали) закладка остаётся как была. `voice: nil` — готовый текст
    /// (из «Команд»): заметка без пометки «голосом».
    public static func attach(text: String, voice: VoiceNote?, to bookmark: inout Bookmark, at date: Date = Date()) {
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasRecording = !(voice?.recordings ?? []).isEmpty
        guard hasText || hasRecording else { return }
        bookmark.note = appending(text, to: bookmark.note)
        if let voice { bookmark.voice = bookmark.voice.map { $0.adding(voice) } ?? voice }
        bookmark.modifiedAt = date
    }

    /// Подпись закладки аудиокниги: «Глава 3 · 4:05» — время от начала главы.
    public static func audioPreview(chapter: String?, secondsInChapter: Double) -> String {
        let clock = Self.clock(secondsInChapter)
        guard let chapter = chapter?.trimmingCharacters(in: .whitespacesAndNewlines), !chapter.isEmpty else { return clock }
        return "\(chapter) · \(clock)"
    }

    /// «4:05», «1:02:03».
    public static func clock(_ seconds: Double) -> String {
        let total = max(Int(seconds.rounded(.down)), 0)
        let hours = total / 3600, minutes = total / 60 % 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

// MARK: - Хранение

extension LibraryStore {
    /// Папка записей голосовых заметок книги — рядом с её заметками: удалили книгу —
    /// ушли и записи; в резервную копию они попадают вместе с папкой книги (ADR-095).
    public func voiceNotesFolder(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent("voice-notes", isDirectory: true)
    }

    /// Файл записи для новой диктовки; папка создаётся.
    public func newVoiceRecordingURL(bookID: UUID, bookmarkID: UUID, at date: Date = Date()) -> URL {
        let folder = voiceNotesFolder(bookID)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Int(date.timeIntervalSince1970)
        return folder.appendingPathComponent("\(bookmarkID.uuidString)-\(stamp).m4a")
    }

    /// Записи закладки, которые лежат на этом устройстве, — по порядку.
    public func voiceRecordings(of bookmark: Bookmark, bookID: UUID) -> [URL] {
        let folder = voiceNotesFolder(bookID)
        return (bookmark.voice?.recordings ?? []).compactMap { name in
            let url = folder.appendingPathComponent((name as NSString).lastPathComponent)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    /// Отметка момента в заметки книги, мимо читалки (её нет на экране): прочитать,
    /// добавить, записать — без ожиданий внутри, поэтому другие записи актора не
    /// вклиниваются. Открытой книге надо сообщить о новых заметках (`.syncDidUpdateBook`).
    public func addMoment(_ bookmark: Bookmark, bookID: UUID) throws -> Bookmark {
        var annotations = annotations(for: bookID)
        let stored = MomentNotes.insert(bookmark, into: &annotations)
        if stored.id == bookmark.id { try save(annotations, for: bookID, notify: false) }
        return stored
    }

    /// Надиктованное — к закладке книги. Закладки уже нет (удалили, пока говорили) — nil.
    @discardableResult
    public func attachVoice(text: String, voice: VoiceNote?, bookmarkID: UUID, bookID: UUID, at date: Date = Date()) throws -> Bookmark? {
        var annotations = annotations(for: bookID)
        guard let index = annotations.bookmarks.firstIndex(where: { $0.id == bookmarkID }) else { return nil }
        MomentNotes.attach(text: text, voice: voice, to: &annotations.bookmarks[index], at: date)
        try save(annotations, for: bookID, notify: false)
        return annotations.bookmarks[index]
    }

    /// Удалить закладку мимо читалки (список закладок аудиокниги) — с меткой удаления
    /// для синхронизации и записями голоса.
    public func removeBookmark(_ id: UUID, bookID: UUID) throws {
        var annotations = annotations(for: bookID)
        guard let bookmark = annotations.bookmarks.first(where: { $0.id == id }) else { return }
        removeVoiceRecordings(of: bookmark, bookID: bookID)
        annotations.removeBookmarks([id])
        try save(annotations, for: bookID, notify: false)
    }

    /// Правка заметки к закладке мимо читалки.
    public func setBookmarkNote(_ note: String?, id: UUID, bookID: UUID, at date: Date = Date()) throws {
        var annotations = annotations(for: bookID)
        guard let index = annotations.bookmarks.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        annotations.bookmarks[index].note = trimmed?.isEmpty == false ? trimmed : nil
        annotations.bookmarks[index].modifiedAt = date
        try save(annotations, for: bookID, notify: false)
    }

    /// Стереть записи закладки (удалили закладку). Ссылки в заметках не трогаем.
    public func removeVoiceRecordings(of bookmark: Bookmark, bookID: UUID) {
        for url in voiceRecordings(of: bookmark, bookID: bookID) { try? FileManager.default.removeItem(at: url) }
    }

    /// Недостающие записи из другой папки (слияние с резервной копией, ADR-095) — по
    /// имени файла: имя несёт закладку и время, одинаковое имя — та же запись.
    public func adoptVoiceRecordings(from folder: URL, bookID: UUID) -> Int {
        let manager = FileManager.default
        let names = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".m4a") }
        guard !names.isEmpty else { return 0 }
        let target = voiceNotesFolder(bookID)
        try? manager.createDirectory(at: target, withIntermediateDirectories: true)
        var added = 0
        for name in names where !manager.fileExists(atPath: target.appendingPathComponent(name).path) {
            if (try? manager.copyItem(at: folder.appendingPathComponent(name), to: target.appendingPathComponent(name))) != nil {
                added += 1
            }
        }
        return added
    }

    /// Сколько места занимают записи голосовых заметок всех книг (ADR-069).
    public func voiceRecordingUsage() async -> (files: Int, bytes: Int64) {
        await load()
        var files = 0
        var bytes: Int64 = 0
        for record in records {
            let folder = voiceNotesFolder(record.id)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            let recordings = names.filter { $0.hasSuffix(".m4a") }
            guard !recordings.isEmpty else { continue }
            files += recordings.count
            bytes += Self.allocatedSize(of: folder)
        }
        return (files, bytes)
    }

    /// Удалить все записи с этого устройства. Текст заметок и пометка «голосом» остаются,
    /// ссылки на файлы — тоже: на других устройствах их и так нет, а дата правки не
    /// меняется — чтобы не перебить чужие ссылки синхронизацией.
    public func removeAllVoiceRecordings() async {
        await load()
        for record in records { try? FileManager.default.removeItem(at: voiceNotesFolder(record.id)) }
    }
}
