import Foundation
import MBookFormats
import MBookLibrary
import MBookOPDS
import SwiftUI

/// «Прочитать позже»: веб-страница без ссылок на книги становится книгой из одной
/// главы — EPUB с картинками внутри. Файл живёт на полке и синхронизируется, как
/// любая книга; источник — адрес страницы, отметка «статья» — для коллекции
/// «Статьи» и чтобы не искать у неё обновлений.
public struct ArticleImporter: Sendable {
    public enum Failure: LocalizedError {
        case noText

        public var errorDescription: String? {
            String(localized: "На странице не нашлось текста статьи — и ссылок на книги тоже.")
        }
    }

    public enum Saved: Sendable {
        case added(String)
        case duplicate(String)
    }

    /// Больше картинок книге статьи ни к чему, и сайту лишняя нагрузка.
    static let maxImages = 40
    static let maxImageBytes = 8 << 20

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Страница → EPUB во временной папке.
    public func book(page data: Data, url: URL) async throws -> (file: URL, article: WebArticle) {
        guard let article = Readability.extract(html: Readability.decode(data), url: url) else { throw Failure.noText }
        let images = await download(Array(article.images.prefix(Self.maxImages)), referer: url)
        let epub = ArticleBook.epub(article, images: images)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("article-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(Self.fileName(article.title) + ".epub")
        try epub.write(to: file)
        return (file, article)
    }

    /// Сохранить страницу статьёй на полку.
    public func save(page data: Data, url: URL, to store: LibraryStore) async throws -> Saved {
        if let known = await store.books().first(where: { $0.isArticle == true && $0.sourceURL == url }) {
            return .duplicate(known.title)
        }
        let (file, _) = try await book(page: data, url: url)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        switch try await store.importBook(from: file) {
        case .imported(let record):
            await store.setSource(bookID: record.id, url: url)
            await store.markArticle(bookID: record.id)
            await Self.ensureCollection(in: store)
            return .added(record.title)
        case .duplicate(let record):
            return .duplicate(record.title)
        }
    }

    /// Картинки статьи — по четыре одновременно; не скачалась — просто выпадет.
    func download(_ urls: [URL], referer: URL) async -> [URL: Data] {
        var result: [URL: Data] = [:]
        var queue = urls[...]
        await withTaskGroup(of: (URL, Data?).self) { group in
            func next() {
                guard let url = queue.popFirst() else { return }
                group.addTask {
                    var request = URLRequest(url: url, timeoutInterval: 30)
                    request.setValue("Mozilla/5.0 (MBook reader)", forHTTPHeaderField: "User-Agent")
                    // Некоторые сайты не отдают картинки без страницы, с которой они.
                    request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
                    guard let (data, response) = try? await session.data(for: request),
                          (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                          data.count <= Self.maxImageBytes, ArticleBook.imageType(data) != nil else { return (url, nil) }
                    return (url, data)
                }
            }
            for _ in 0..<4 { next() }
            for await (url, data) in group {
                if let data { result[url] = data }
                next()
            }
        }
        return result
    }

    static func fileName(_ title: String) -> String {
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t")).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "article" : String(cleaned.prefix(80))
    }

    /// Умная коллекция «Статьи» — сама, с первой статьёй, и только один раз:
    /// удалили — значит, не нужна.
    static func ensureCollection(in store: LibraryStore, defaults: UserDefaults = .standard) async {
        let key = "articles.smartCollectionCreated"
        guard !defaults.bool(forKey: key) else { return }
        defaults.set(true, forKey: key)
        let list = await store.smartCollections()
        guard !list.contains(where: { $0.rules.contains(.article) || $0.id == SmartCollection.articles.id }) else { return }
        // Постоянный id: созданная на двух устройствах, после синхронизации она одна (ADR-082).
        try? await store.saveSmartCollection(SmartCollection.articles)
    }
}

// MARK: - Сборник

/// «Собрать сборник»: несколько статей — главами одной книги, чтобы прочитать
/// подряд, как журнал.
public struct ArticleDigestView: View {
    let store: LibraryStore
    let onDone: () -> Void
    @State private var articles: [BookRecord] = []
    @State private var selected: Set<UUID> = []
    @State private var title = ArticleDigestView.defaultTitle()
    @State private var removeSources = false
    @State private var isWorking = false
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, onDone: @escaping () -> Void) {
        self.store = store
        self.onDone = onDone
    }

    static func defaultTitle(_ date: Date = Date()) -> String {
        String(localized: "Статьи — \(date.formatted(date: .long, time: .omitted))")
    }

    public var body: some View {
        NavigationStack {
            Form {
                if articles.isEmpty {
                    Section {
                        Text("Статей на полке пока нет. Поделитесь страницей из браузера с MBook или вставьте её адрес в «По ссылке…» — она станет книгой.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section { TextField("Название", text: $title) }
                    Section {
                        ForEach(articles) { article in
                            Toggle(isOn: Binding(
                                get: { selected.contains(article.id) },
                                set: { if $0 { selected.insert(article.id) } else { selected.remove(article.id) } }
                            )) {
                                VStack(alignment: .leading) {
                                    Text(article.title).lineLimit(2)
                                    Text(article.sourceURL?.host() ?? "").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    } header: {
                        Text("Непрочитанные статьи")
                    }
                    Section {
                        Toggle("Убрать собранные статьи с полки", isOn: $removeSources)
                    } footer: {
                        Text("Каждая статья станет главой, картинки сохранятся.")
                    }
                }
                if let message {
                    Section { Text(message).foregroundStyle(.secondary) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Сборник статей")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { onDone(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView()
                    } else {
                        Button("Собрать") { Task { await build() } }
                            .disabled(selected.count < 2 || title.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .task { await load() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }

    private func load() async {
        articles = await store.books()
            .filter { $0.isArticle == true && !$0.isFinished && $0.progression < 0.05 }
            .sorted { $0.addedAt < $1.addedAt }
        selected = Set(articles.map(\.id))
    }

    private func build() async {
        isWorking = true
        defer { isWorking = false }
        let chosen = articles.filter { selected.contains($0.id) }
        var pieces: [ArticleBook.Piece] = []
        for record in chosen {
            let url = await store.fileURL(for: record)
            if let data = try? Data(contentsOf: url), let piece = ArticleBook.piece(from: data) { pieces.append(piece) }
        }
        guard pieces.count >= 2 else {
            message = String(localized: "Не получилось прочитать статьи — собрать можно только сохранённые в MBook.")
            return
        }
        let name = title.trimmingCharacters(in: .whitespaces)
        let data = ArticleBook.anthology(title: name, pieces: pieces, language: chosen.first?.language ?? "ru")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("digest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(ArticleImporter.fileName(name) + ".epub")
            try data.write(to: file)
            _ = try await store.importBook(from: file)
            if removeSources { for record in chosen { await store.delete(record) } }
            message = String(localized: "«\(name)» — на полке: \(pieces.count) статей.")
            await load()
            onDone()
        } catch {
            message = error.localizedDescription
        }
    }
}
