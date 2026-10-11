import CoreGraphics
import ImageIO
import MBookDomain
import MBookLibrary
import MBookSearch
import SwiftUI

/// Выдача поиска по всей библиотеке (ADR-051): книги — обложка, название, число
/// мест и фрагменты с подсветкой; отдельно — цитаты и заметки. Нажатие открывает
/// книгу ровно на найденном месте, совпадение подсвечено, как у поиска в книге.
/// Поле поиска — снаружи: на iPhone это поле полки, на Mac — поле окна библиотеки.
public struct LibraryTextSearchView: View {
    let center: LibrarySearchCenter
    let query: String
    let books: [BookRecord]
    let onOpen: (BookRecord) -> Void

    @State private var results: LibrarySearchCenter.Results?
    @State private var isSearching = false
    /// Книги, где раскрыли все места.
    @State private var expanded: [UUID: [LibraryTextHit]] = [:]
    @State private var showsAllNotes = false
    @State private var covers: [UUID: CGImage] = [:]
    /// «По бумажной странице» (ADR-097) — прямо из поиска.
    @State private var showsPaperFinder = false

    public init(center: LibrarySearchCenter, query: String, books: [BookRecord], onOpen: @escaping (BookRecord) -> Void) {
        self.center = center
        self.query = query
        self.books = books
        self.onOpen = onOpen
    }

    private struct Request: Equatable {
        let query: String
        let revision: Int
    }

    private var records: [UUID: BookRecord] {
        Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static let collapsedNotes = 5

    public var body: some View {
        List {
            if let progress = center.progress {
                Section { progressRow(progress) }
            }
            if let results {
                let found = results.books.filter { records[$0.bookID] != nil }
                if !results.notes.isEmpty {
                    notesSection(results)
                }
                if !results.diary.isEmpty {
                    DiarySearchSection(matches: results.diary, store: center.store, books: books)
                }
                ForEach(found) { result in
                    if let record = records[result.bookID] {
                        bookSection(result, record: record, query: results.query)
                    }
                }
                if !results.isEmpty { indexSection }
            }
        }
        .overlay { placeholder }
        .sheet(isPresented: $showsPaperFinder) {
            LibraryPaperFinder(books: books, onOpen: onOpen)
        }
        .task(id: Request(query: query.trimmed, revision: center.revision)) { await run() }
        .task { await center.refreshStatistics() }
    }

    // MARK: - Поиск

    private func run() async {
        let text = query.trimmed
        guard !LibraryQuery(text).isEmpty else {
            results = nil
            expanded = [:]
            return
        }
        // Человек ещё печатает: запрос уходит, когда он остановился.
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        isSearching = true
        let found = await center.search(text)
        guard !Task.isCancelled else { return }
        if found.query != results?.query {
            expanded = [:]
            showsAllNotes = false
        }
        results = found
        isSearching = false
    }

    @ViewBuilder
    private var placeholder: some View {
        if LibraryQuery(query.trimmed).isEmpty {
            ContentUnavailableView {
                Label("Поиск по тексту книг", systemImage: "text.magnifyingglass")
            } description: {
                Text("Слова ищутся в любой форме: «Наташу» найдёт и «Наташа», и «Наташей». Фраза в кавычках — ровно такая. Заодно — в ваших цитатах и заметках.")
            } actions: {
                Button("Найти по бумажной странице", systemImage: "text.viewfinder") { showsPaperFinder = true }
            }
        } else if let results, results.isEmpty, !isSearching {
            ContentUnavailableView {
                Label("Ничего не нашлось", systemImage: "magnifyingglass")
            } description: {
                if center.progress != nil {
                    Text("Библиотека ещё индексируется — часть книг пока не просмотрена.")
                } else {
                    Text("Ни в тексте книг, ни в цитатах и заметках нет «\(query.trimmed)».")
                }
            }
        } else if results == nil {
            ProgressView()
        }
    }

    private func progressRow(_ progress: LibrarySearchCenter.Progress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
            Text("Индексирую «\(progress.title)» — \(progress.done + 1) из \(progress.total)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Цитаты и заметки

    private func notesSection(_ results: LibrarySearchCenter.Results) -> some View {
        let notes = showsAllNotes ? results.notes : Array(results.notes.prefix(Self.collapsedNotes))
        return Section("Цитаты и заметки") {
            ForEach(notes) { match in
                if let record = records[match.bookID] {
                    Button { open(match, record: record) } label: { noteRow(match, record: record) }
                        .buttonStyle(.plain)
                }
            }
            if !showsAllNotes, results.notes.count > Self.collapsedNotes {
                Button("Показать все (\(results.notes.count))") { showsAllNotes = true }
            }
        }
    }

    private func noteRow(_ match: NoteMatch, record: BookRecord) -> some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(match.color)
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 4) {
                if case .bookmark = match.kind {
                    Label("Закладка", systemImage: "bookmark").font(.caption).foregroundStyle(.secondary)
                }
                Text(Self.highlighted(match.text, match.textHighlights))
                    .font(.system(.callout, design: .serif))
                    .lineLimit(5)
                if let note = match.note {
                    Text(Self.highlighted(note, match.noteHighlights))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                }
                TagLine(match.tags, highlighted: match.matchedTags)
                Text(record.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    // MARK: - Книги

    private func bookSection(_ result: LibraryTextResult, record: BookRecord, query: LibraryQuery) -> some View {
        let hits = expanded[result.bookID] ?? result.hits
        return Section {
            HStack(spacing: 12) {
                cover(record)
                VStack(alignment: .leading, spacing: 3) {
                    Text(record.title).font(.headline).lineLimit(2)
                    Text(record.authorLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Text("Совпадений: \(result.count)").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
            ForEach(hits) { hit in
                Button { open(hit, record: record) } label: {
                    Text(Self.highlighted(hit.snippet, hit.highlights))
                        .font(.callout)
                        .lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if expanded[result.bookID] == nil, result.count > result.hits.count {
                Button(result.count > 200 ? String(localized: "Показать первые 200") : String(localized: "Показать все (\(result.count))")) {
                    Task { expanded[result.bookID] = await center.hits(bookID: result.bookID, query: query) }
                }
            }
        }
    }

    private func cover(_ record: BookRecord) -> some View {
        ZStack {
            if let image = covers[record.id] {
                Color.clear.overlay { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill) }
            } else {
                LinearGradient(colors: [.indigo.opacity(0.85), .teal.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .frame(width: 36, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task(id: record.id) {
            guard covers[record.id] == nil, record.hasCover, let data = await center.store.coverData(for: record) else { return }
            covers[record.id] = Self.thumbnail(data)
        }
    }

    static func thumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 160,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private var indexSection: some View {
        Section {
            LabeledContent("Книг в индексе", value: "\(center.statistics.searchable)")
            LabeledContent("Размер индекса", value: Int64(center.statistics.fileSize).formatted(.byteCount(style: .file)))
            Button("Перестроить индекс") { center.rebuild() }
                .disabled(center.progress != nil)
        } footer: {
            Text("Комиксы, аудиокниги и сканы без текстового слоя не индексируются.")
        }
    }

    // MARK: - Переход

    private func open(_ hit: LibraryTextHit, record: BookRecord) {
        IntentRouter.shared.textJump = LibrarySearchJump(bookID: record.id, hit: hit.searchHit, text: hit.matchedText)
        onOpen(record)
    }

    private func open(_ match: NoteMatch, record: BookRecord) {
        switch match.kind {
        case .highlight(let highlight):
            IntentRouter.shared.highlight = highlight.id
        case .bookmark(let bookmark):
            IntentRouter.shared.handoff = HandoffJump(bookID: record.id, locator: bookmark.locator)
        }
        onOpen(record)
    }

    /// Фрагмент с подсвеченными словами запроса.
    static func highlighted(_ text: String, _ ranges: [NSRange]) -> AttributedString {
        let string = text as NSString
        var result = AttributedString()
        var cursor = 0
        for range in ranges.sorted(by: { $0.location < $1.location })
        where range.location >= cursor && range.location + range.length <= string.length {
            result += AttributedString(string.substring(with: NSRange(location: cursor, length: range.location - cursor)))
            var mark = AttributedString(string.substring(with: range))
            mark.backgroundColor = Color.yellow.opacity(0.45)
            mark.inlinePresentationIntent = .stronglyEmphasized
            result += mark
            cursor = range.location + range.length
        }
        result += AttributedString(string.substring(from: cursor))
        return result
    }
}

extension NoteMatch {
    var color: Color {
        switch kind {
        case .highlight(let highlight): highlight.color.digestColor
        case .bookmark: .secondary.opacity(0.5)
        }
    }
}
