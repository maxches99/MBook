import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// Асинхронный книжный клуб (ADR-098): общая папка, у каждого участника свой файл
/// пометок на книгу и устройство. Проход по книге публикует свои цитаты, заметки,
/// ответы и границу дочитанного, забирает свои ответы с других устройств и
/// собирает слои друзей в смещениях этой копии книги. Что из слоёв видно — решает
/// читалка гейтом `SpoilerGate` по границе дочитанного; здесь ничего не прячется.
public actor BookClubEngine {
    public struct Report: Sendable, Equatable {
        /// Сколько друзей с этой книгой.
        public var layers = 0
        public var notes = 0
        public var lost = 0
        public var published = false

        public init() {}
    }

    private let store: LibraryStore
    private let transport: any BookClubTransport
    private let me: ClubMember
    private let deviceID: String
    /// Делиться цитатами и заметками из книги. Ответы и реакции уходят всегда — их
    /// пишут для клуба.
    private let shareMine: Bool

    public init(store: LibraryStore, transport: any BookClubTransport, me: ClubMember, deviceID: String, shareMine: Bool = true) {
        self.store = store
        self.transport = transport
        self.me = me
        self.deviceID = deviceID
        self.shareMine = shareMine
    }

    /// Текст глав книги — те же единицы, что у смещений цитат.
    static func texts(of record: BookRecord, in store: LibraryStore) async throws -> (texts: [String], spineVersion: Int?) {
        let document = try await store.open(record)
        let search = BookSearchService(document: document, settings: ReaderSettings())
        var texts: [String] = []
        for index in 0..<document.spine.count {
            texts.append(await search.chapterText(at: index))
        }
        return (texts, document.spineVersion == 1 ? nil : document.spineVersion)
    }

    static func info(_ record: BookRecord, texts: [String], spineVersion: Int?) -> ClubBookInfo {
        ClubBookInfo(hash: record.contentHash, title: record.title, authors: record.authors, isbn: record.isbn,
                     spineVersion: spineVersion, chapterSizes: texts.map { ($0 as NSString).length })
    }

    /// Проход по одной книге.
    @discardableResult
    public func pass(_ record: BookRecord, now: Date = Date()) async throws -> Report {
        guard !record.format.isAudio else { return Report() }
        let (texts, spineVersion) = try await Self.texts(of: record, in: store)
        let info = Self.info(record, texts: texts, spineVersion: spineVersion)
        var report = Report()
        try await transport.publish(me)
        let files = await transport.files()
        let members = Dictionary(await transport.members().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        // Свои другие устройства: ответы, метки удаления и граница дочитанного.
        let ownFiles = files.filter { $0.memberID == me.id && $0.book.hash == record.contentHash && $0.book.spineVersion == spineVersion }
        let otherDevices = ownFiles.filter { $0.deviceID != deviceID }
        let remoteMine = otherDevices.map { $0.notes.filter { $0.origin == .club } }
        let remoteFurthest = otherDevices.compactMap(\.furthest).max()
        let state = try await store.updateClubState(for: record.id) { state in
            state.mine = ClubMerge.merged([state.mine] + remoteMine)
            if let remoteFurthest { state.reveal(upTo: remoteFurthest) }
        }

        // Свой файл.
        let own = await store.annotations(for: record.id)
        var notes: [MarginNote] = []
        if shareMine {
            for highlight in own.highlights where texts.indices.contains(highlight.spineIndex) {
                let anchor = MarginAnchor.make(in: texts[highlight.spineIndex] as NSString, spineIndex: highlight.spineIndex,
                                               start: highlight.startOffset, end: highlight.endOffset, text: highlight.text)
                notes.append(MarginNote(highlight: highlight, anchor: anchor))
            }
            for bookmark in own.bookmarks where bookmark.note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                && texts.indices.contains(bookmark.spineIndex) {
                let chapter = texts[bookmark.spineIndex] as NSString
                let start = min(max(bookmark.characterOffset, 0), chapter.length)
                let anchor = MarginAnchor.make(in: chapter, spineIndex: bookmark.spineIndex, start: start, end: min(start + 60, chapter.length))
                notes.append(MarginNote(bookmark: bookmark, anchor: anchor))
            }
        }
        notes += state.mine
        let hasFile = files.contains { $0.memberID == me.id && $0.deviceID == deviceID && $0.book.hash == record.contentHash }
        if !notes.isEmpty || hasFile || state.furthest != nil {
            try await transport.publish(ClubNotesFile(memberID: me.id, deviceID: deviceID, book: info, notes: ClubMerge.sorted(notes),
                                                      furthest: state.furthest, updatedAt: now))
            report.published = true
        }

        // Слои друзей.
        var layers: [FriendLayer] = []
        let byMember = Dictionary(grouping: files.filter { $0.memberID != me.id }, by: \.memberID)
        for (memberID, memberFiles) in byMember {
            guard let found = Self.bestBook(memberFiles, mine: info, texts: texts) else { continue }
            let resolver = MarginAnchorResolver(
                texts: texts, sourceSizes: found.book.chapterSizes,
                sameFile: found.kind == .sameFile && found.book.spineVersion == spineVersion)
            var placed: [FriendNote] = []
            var lost = 0
            for note in found.notes {
                if let place = resolver.place(note.anchor) {
                    placed.append(FriendNote(note: note, spineIndex: place.spineIndex, startOffset: place.startOffset,
                                             endOffset: note.kind == .quote ? place.endOffset : place.startOffset, exact: place.exact))
                } else {
                    lost += 1
                }
            }
            guard !placed.isEmpty || lost > 0 else { continue }
            let member = members[memberID]
            layers.append(FriendLayer(
                id: FriendLayer.clubID(memberID), source: .club, memberID: memberID,
                name: member?.name ?? String(localized: "Участник клуба"), color: member?.color ?? ClubMember.defaultColor(for: memberID),
                notes: placed, lost: lost, match: found.kind, updatedAt: now))
            report.notes += placed.count
            report.lost += lost
        }
        report.layers = layers.count
        let fresh = layers
        try await store.updateClubState(for: record.id) { state in
            // Ушедшие из клуба и сменившие книгу — прочь; присланные файлом слои остаются.
            let ids = Set(fresh.map(\.id))
            state.layers.removeAll { $0.source == .club && !ids.contains($0.id) }
            for layer in fresh { state.upsert(layer) }
        }
        return report
    }

    /// Книга участника, которая лучше всего совпадает с этой: тот же файл, потом то же
    /// произведение по названию и автору, потом по тексту пометок; среди равных — с
    /// большим числом пометок. Копии устройств одной книги сливаются.
    static func bestBook(_ files: [ClubNotesFile], mine: ClubBookInfo, texts: [String])
        -> (kind: ClubBookMatch.Kind, book: ClubBookInfo, notes: [MarginNote])? {
        var best: (kind: ClubBookMatch.Kind, book: ClubBookInfo, notes: [MarginNote])?
        for (_, group) in Dictionary(grouping: files, by: { $0.book.hash }) {
            guard let newest = group.max(by: { $0.updatedAt < $1.updatedAt }) else { continue }
            let notes = ClubMerge.memberNotes(group)
            var kind = ClubBookMatch.kind(mine: mine, theirs: newest.book)
            if kind == nil, ClubBookMatch.worthTextCheck(mine: mine, theirs: newest.book), ClubBookMatch.textMatches(notes, in: texts) {
                kind = .sameText
            }
            guard let kind else { continue }
            if let current = best, (current.kind, current.notes.count) >= (kind, notes.count) { continue }
            best = (kind, newest.book, notes)
        }
        return best
    }

    /// Все книги, где есть что публиковать или что забрать: с цитатами, заметками
    /// закладок или пометками клуба. Возвращает, сколько книг прошли.
    public func passAll() async -> (books: Int, failures: [String]) {
        var count = 0
        var failures: [String] = []
        for record in await store.books() where !record.format.isAudio {
            let own = await store.annotations(for: record.id)
            let club = await store.clubState(for: record.id)
            let hasNotes = !own.highlights.isEmpty || own.bookmarks.contains { $0.note?.isEmpty == false }
            guard hasNotes || !club.isEmpty else { continue }
            do {
                try await pass(record)
                count += 1
            } catch {
                failures.append("\(record.title): \(error.localizedDescription)")
            }
        }
        return (count, failures)
    }
}

// MARK: - Слой друга из присланного файла

extension SharedNotesImporter {
    /// «Пометки друга — по мере чтения»: заметки из `.mbookshare` ложатся не слоем
    /// ADR-063, а слоем друга с гейтом спойлеров. Цитаты и закладки с заметкой —
    /// рукописные заметки в такой слой не идут (на странице их не нарисовать).
    func attachAsFriend(_ package: SharePackage, to record: BookRecord) async throws -> (layer: FriendLayer, lost: Int) {
        let (texts, spineVersion) = try await BookClubEngine.texts(of: record, in: store)
        let manifest = package.manifest
        let sameFile = manifest.contentHash == record.contentHash && manifest.spineVersion == spineVersion
        let resolver = MarginAnchorResolver(texts: texts, sourceSizes: manifest.chapterSizes, sameFile: sameFile)
        var notes: [MarginNote] = []
        for highlight in package.notes.highlights {
            let context = package.notes.contexts[highlight.id]
            let anchor = MarginAnchor(spineIndex: highlight.spineIndex, startOffset: highlight.startOffset, endOffset: highlight.endOffset,
                                      text: highlight.text, before: context?.before ?? "", after: context?.after ?? "")
            notes.append(MarginNote(highlight: highlight, anchor: anchor))
        }
        for bookmark in package.notes.bookmarks where bookmark.note?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            let context = package.notes.contexts[bookmark.id]
            let probe = bookmark.preview.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "…")))
            let anchor = MarginAnchor(spineIndex: bookmark.spineIndex, startOffset: bookmark.characterOffset,
                                      endOffset: bookmark.characterOffset, text: probe.count >= 8 ? probe : "",
                                      before: context?.before ?? "", after: context?.after ?? "")
            notes.append(MarginNote(bookmark: bookmark, anchor: anchor))
        }
        var placed: [FriendNote] = []
        var lost = 0
        for note in notes {
            if let place = resolver.place(note.anchor) {
                placed.append(FriendNote(note: note, spineIndex: place.spineIndex, startOffset: place.startOffset,
                                         endOffset: note.kind == .quote ? place.endOffset : place.startOffset, exact: place.exact))
            } else {
                lost += 1
            }
        }
        let sender = manifest.senderID?.uuidString ?? manifest.id.uuidString
        let layer = FriendLayer(
            id: FriendLayer.fileID(sender), source: .file, memberID: sender,
            name: manifest.senderName ?? String(localized: "Друг"), color: ClubMember.defaultColor(for: sender),
            notes: placed, lost: lost)
        try await store.updateClubState(for: record.id) { state in state.upsert(layer) }
        return (layer, lost)
    }
}
