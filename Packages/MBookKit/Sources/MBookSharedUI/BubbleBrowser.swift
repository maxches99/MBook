import MBookLibrary
import SwiftUI
import WebKit

/// Ответ сайта на запрос той же сессией.
public struct BubbleResponse: Sendable {
    public var status: Int
    public var mimeType: String
    public var url: URL?
    public var data: Data

    public init(status: Int, mimeType: String, url: URL?, data: Data) {
        self.status = status
        self.mimeType = mimeType
        self.url = url
        self.data = data
    }
}

public enum BubbleError: LocalizedError, Equatable {
    case needsLogin
    /// Выпуска нет в вашей библиотеке: сайт его не отдаёт.
    case notOwned
    case noPages
    case page(Int)

    public var errorDescription: String? {
        switch self {
        case .needsLogin:
            String(localized: "Bubble просит войти. Войдите на сайте и нажмите «В MBook» ещё раз.")
        case .notOwned:
            String(localized: "Этого выпуска нет в вашей библиотеке Bubble: сайт отдаёт только купленные и бесплатные комиксы.")
        case .noPages:
            String(localized: "У выпуска нет страниц.")
        case .page(let number):
            String(localized: "Страница \(number) не скачалась.")
        }
    }
}

/// Запросы к bubble.ru изнутри браузера с вашим входом: отдельный невидимый
/// `WKWebView` с тем же хранилищем. Он стоит на лёгкой странице сайта
/// (`robots.txt`) и делает `fetch` оттуда — куки, заголовки и происхождение
/// те же, что у ридера сайта, и загрузка не мешает листать сайт в видимом окне.
@MainActor
final class BubbleWebLoader: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private var ready: CheckedContinuation<Void, Error>?
    private var isReady = false

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 10, height: 10), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
    }

    func load(_ url: URL, accept: String?) async throws -> BubbleResponse {
        try await prepare()
        let script = """
        const headers = accept ? {'Accept': accept, 'X-Requested-With': 'XMLHttpRequest'} : {};
        const response = await fetch(url, {credentials: 'include', headers});
        const bytes = new Uint8Array(await response.arrayBuffer());
        let binary = '';
        for (let i = 0; i < bytes.length; i += 0x8000) {
            binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
        }
        return {status: response.status, type: response.headers.get('content-type') || '', url: response.url, body: btoa(binary)};
        """
        let result = try await webView.callAsyncJavaScript(
            script, arguments: ["url": url.absoluteString, "accept": accept ?? ""], contentWorld: .defaultClient
        )
        guard let object = result as? [String: Any] else { throw URLError(.cannotParseResponse) }
        return BubbleResponse(
            status: (object["status"] as? NSNumber)?.intValue ?? 0,
            mimeType: object["type"] as? String ?? "",
            url: (object["url"] as? String).flatMap(URL.init(string:)),
            data: (object["body"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        )
    }

    private func prepare() async throws {
        if isReady, Bubble.owns(webView.url) { return }
        try await withCheckedThrowingContinuation { continuation in
            ready = continuation
            webView.load(URLRequest(url: URL(string: "https://bubble.ru/robots.txt")!))
        }
        isReady = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        ready?.resume()
        ready = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        ready?.resume(throwing: error)
        ready = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        ready?.resume(throwing: error)
        ready = nil
    }
}

/// Очередь выпусков Bubble: по одному, страницы — подряд, с паузой между
/// выпусками. Выпуск → CBZ с ComicInfo.xml → полка, источник — ридер выпуска.
@MainActor
@Observable
public final class BubbleImporter {
    public typealias Load = @MainActor (URL, _ accept: String?) async throws -> BubbleResponse

    public struct Failure: Identifiable, Hashable {
        public let id = UUID()
        public let single: Int
        public let message: String
    }

    public private(set) var queue: [Int] = []
    public private(set) var done = 0
    public private(set) var total = 0
    public private(set) var added: [String] = []
    public private(set) var skipped = 0
    public private(set) var failures: [Failure] = []
    public private(set) var isRunning = false
    /// Выпуск, который качается сейчас: название и страницы.
    public private(set) var current: String?
    public private(set) var pageProgress: (done: Int, total: Int)?
    /// Сайт просит войти — очередь остановлена.
    public private(set) var needsLogin = false

    private let store: LibraryStore
    private let load: Load
    /// Пауза между выпусками, секунды.
    let pause: Double
    private var task: Task<Void, Never>?
    /// «Моя библиотека» — полные названия и страницы товаров; читается раз за сеанс.
    private var library: [Int: Bubble.LibraryItem]?
    private var products: [URL: Bubble.Product] = [:]

    public init(store: LibraryStore, pause: Double = 2, load: Load? = nil) {
        self.store = store
        self.pause = pause
        if let load {
            self.load = load
        } else {
            let loader = BubbleWebLoader()
            self.load = { url, accept in try await loader.load(url, accept: accept) }
        }
    }

    public func enqueue(_ singles: [Int]) {
        let fresh = singles.filter { !queue.contains($0) }
        queue += fresh
        total += fresh.count
        needsLogin = false
        start()
    }

    public func cancel() {
        task?.cancel()
        task = nil
        queue = []
        current = nil
        pageProgress = nil
        isRunning = false
    }

    /// Дождаться конца очереди — для тестов.
    func finish() async {
        await task?.value
    }

    private func start() {
        guard task == nil, !queue.isEmpty else { return }
        isRunning = true
        task = Task { [weak self] in
            let known = Set(await self?.store.books().compactMap(\.sourceURL) ?? [])
            while let self, !Task.isCancelled, let single = self.queue.first {
                self.queue.removeFirst()
                let source = Bubble.reader(single)
                if known.contains(source) {
                    self.skipped += 1
                    self.done += 1
                    continue
                }
                await self.importSingle(single, source: source)
                self.current = nil
                self.pageProgress = nil
                self.done += 1
                if !self.queue.isEmpty, !Task.isCancelled { try? await Task.sleep(for: .seconds(self.pause)) }
            }
            self?.current = nil
            self?.pageProgress = nil
            self?.isRunning = false
            self?.task = nil
        }
    }

    private func importSingle(_ single: Int, source: URL) async {
        do {
            let file = try await comic(single)
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            switch try await store.importBook(from: file) {
            case .imported(let record):
                await store.setSource(bookID: record.id, url: source)
                added.append(record.title)
            case .duplicate(let record):
                if record.sourceURL == nil { await store.setSource(bookID: record.id, url: source) }
                skipped += 1
            }
        } catch BubbleError.needsLogin {
            // Без входа упрётся и всё остальное.
            needsLogin = true
            failures.append(Failure(single: single, message: BubbleError.needsLogin.localizedDescription))
            cancel()
        } catch is CancellationError {
        } catch {
            failures.append(Failure(single: single, message: error.localizedDescription))
        }
    }

    /// Выпуск → CBZ во временной папке.
    func comic(_ id: Int) async throws -> URL {
        let response = try await load(Bubble.single(id), "application/json")
        try Self.check(response)
        guard (200..<300).contains(response.status) else {
            throw [403, 404, 405].contains(response.status) ? BubbleError.notOwned : URLError(.badServerResponse)
        }
        let single = try Bubble.single(json: response.data)
        guard !single.pages.isEmpty else { throw BubbleError.noPages }

        let item = await libraryItem(id)
        let product = await product(item?.product)
        let comic = Bubble.Comic(single: single, item: item, product: product)
        current = comic.title
        pageProgress = (0, single.pages.count)

        var pages: [Bubble.PageImage] = []
        for (index, url) in single.pages.enumerated() {
            try Task.checkCancellation()
            pages.append(try await page(url, number: index + 1))
            pageProgress = (index + 1, single.pages.count)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bubble-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(comic.fileName)
        try Bubble.cbz(comic, pages: pages).write(to: file)
        return file
    }

    /// Страница: картинка, со второй попытки, если сеть моргнула.
    private func page(_ url: URL, number: Int) async throws -> Bubble.PageImage {
        var lastError: Error = BubbleError.page(number)
        for attempt in 0..<2 {
            if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
            do {
                let response = try await load(url, nil)
                try Self.check(response)
                if (200..<300).contains(response.status), !response.data.isEmpty, !response.mimeType.lowercased().hasPrefix("text/") {
                    return Bubble.PageImage(data: response.data, mimeType: response.mimeType)
                }
            } catch BubbleError.needsLogin {
                throw BubbleError.needsLogin
            } catch {
                lastError = error
            }
        }
        throw lastError is BubbleError ? lastError : BubbleError.page(number)
    }

    /// Сайт отправил на вход (перенаправление на `?openLogin=true`) или сессия истекла.
    static func check(_ response: BubbleResponse) throws {
        if [401, 419].contains(response.status) || Bubble.asksToLogIn(response.url) { throw BubbleError.needsLogin }
    }

    private func libraryItem(_ id: Int) async -> Bubble.LibraryItem? {
        if library == nil {
            if let response = try? await load(Bubble.library, nil), (200..<300).contains(response.status), !Bubble.asksToLogIn(response.url) {
                let html = String(decoding: response.data, as: UTF8.self)
                library = Dictionary(Bubble.libraryItems(html: html).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            } else {
                return nil
            }
        }
        return library?[id]
    }

    private func product(_ url: URL?) async -> Bubble.Product? {
        guard let url else { return nil }
        if let known = products[url] { return known }
        guard let response = try? await load(url, nil), (200..<300).contains(response.status) else { return nil }
        let product = Bubble.product(html: String(decoding: response.data, as: UTF8.self))
        products[url] = product
        return product
    }
}

/// Что на открытой странице сайта: выпуск (ридер, товар) или список (библиотека).
@MainActor
@Observable
final class BubbleBrowserModel {
    let browser = SourceBrowserModel(home: Bubble.library, fileTypes: [], folderPrefix: "bubble")
    /// Открытый выпуск: ридер или товар, который уже в библиотеке.
    private(set) var single: Int?
    private(set) var singleTitle: String?
    /// Выпуски, которые открываются ридером с этой страницы, — «Забрать все».
    private(set) var singlesOnPage: [Int] = []

    init() {
        browser.onPageLoaded = { [weak self] in await self?.recognize() }
    }

    var asksToLogIn: Bool { Bubble.asksToLogIn(browser.url) }

    func recognize() async {
        let url = browser.url
        if let id = Bubble.readerID(url) {
            single = id
            singleTitle = nil
            singlesOnPage = []
            return
        }
        guard Bubble.owns(url), !asksToLogIn else {
            single = nil
            singlesOnPage = []
            return
        }
        // Кнопки «Читать» из отрисованной страницы: в разметке они есть и у
        // рекомендаций (`<template x-if>` «куплено ли»), а на экран попадают
        // только ваши выпуски.
        let script = #"""
        Array.from(document.querySelectorAll('a[href*="/reader/"], [\\@click*="/reader/"], [x-on\\:click*="/reader/"]'))
            .map(el => (el.getAttribute('href') || '') + ' ' + (el.getAttribute('@click') || el.getAttribute('x-on:click') || ''))
        """#
        let links = (try? await browser.webView.evaluateJavaScript(script)) as? [String] ?? []
        let readable = Bubble.readerIDs(html: links.joined(separator: "\n"))
        if Bubble.isProductPage(url) {
            let product = Bubble.product(html: await browser.html())
            let own = product.singles.filter(readable.contains)
            single = own.count == 1 ? own[0] : nil
            singleTitle = product.title
            singlesOnPage = own.count > 1 ? own : []
        } else {
            single = nil
            singleTitle = nil
            singlesOnPage = readable
        }
    }
}

/// Bubble: сайт как есть, вход — ваш. «В MBook» у выпуска в ридере или на
/// странице товара, «Забрать все» — в «Моей библиотеке» и бесплатных комиксах.
public struct BubbleBrowser: View {
    @State private var model = BubbleBrowserModel()
    @State private var importer: BubbleImporter
    @State private var confirmsAll = false
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, onChange: @escaping () -> Void) {
        _importer = State(wrappedValue: BubbleImporter(store: store))
        self.onChange = onChange
    }

    public var body: some View {
        NavigationStack {
            SourceBrowserScaffold(
                browser: model.browser,
                fallbackTitle: "Bubble",
                errorTitle: String(localized: "Сайт не открылся"),
                errorHint: String(localized: "Проверьте сеть и попробуйте ещё раз."),
                onDone: {
                    onChange()
                    dismiss()
                },
                tools: { sectionsMenu },
                bottom: { bottomBar }
            )
            .confirmationDialog(
                String(localized: "Забрать \(model.singlesOnPage.count) выпусков в MBook?"),
                isPresented: $confirmsAll, titleVisibility: .visible
            ) {
                Button("Забрать все") { importer.enqueue(model.singlesOnPage) }
            } message: {
                Text("Выпуски скачаются по одному. Уже добавленные пропускаются.")
            }
            .onChange(of: importer.added.count) { onChange() }
        }
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 700)
        #endif
    }

    private var sectionsMenu: some View {
        Menu {
            ForEach(Bubble.bookmarks) { bookmark in
                Button(bookmark.title) { model.browser.open(bookmark.url) }
            }
        } label: {
            Label("Разделы", systemImage: "list.bullet")
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if importer.isRunning || importer.total > 0 {
                progress
            }
            if model.asksToLogIn || importer.needsLogin {
                Text("Купленные комиксы Bubble открываются только после входа. Войдите на сайте — кодом из письма или через ВКонтакте; MBook данных входа не видит.")
                    .font(.caption).foregroundStyle(importer.needsLogin ? .orange : .secondary)
            }
            HStack(spacing: 10) {
                if let single = model.single {
                    if let title = model.singleTitle {
                        Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Button {
                        importer.enqueue([single])
                    } label: {
                        Label("В MBook", systemImage: "arrow.down.to.line")
                    }
                    .buttonStyle(.borderedProminent)
                }
                if model.singlesOnPage.count > 0 {
                    Button {
                        confirmsAll = true
                    } label: {
                        Label("Забрать все (\(model.singlesOnPage.count))", systemImage: "square.and.arrow.down.on.square")
                    }
                    .buttonStyle(.bordered)
                    Spacer(minLength: 0)
                }
            }
            if model.single == nil, model.singlesOnPage.isEmpty, !model.asksToLogIn, importer.total == 0 {
                Text("Откройте «Мою библиотеку» или выпуск в ридере — появится «В MBook».")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if importer.isRunning {
                    // Полоса идёт и внутри выпуска — по страницам.
                    let pages = importer.pageProgress.map { Double($0.done) / Double(max($0.total, 1)) } ?? 0
                    ProgressView(value: Double(importer.done) + pages, total: Double(max(importer.total, 1)))
                    if let pages = importer.pageProgress, importer.total == 1 {
                        Text("стр. \(pages.done) из \(pages.total)").font(.caption.monospacedDigit())
                    } else {
                        Text("\(importer.done) из \(importer.total)").font(.caption.monospacedDigit())
                    }
                    Button("Стоп") { importer.cancel() }.buttonStyle(.borderless).font(.caption)
                } else {
                    Group {
                        if importer.skipped > 0 {
                            Text("Добавлено: \(importer.added.count), уже были: \(importer.skipped)")
                        } else {
                            Text("Добавлено: \(importer.added.count)")
                        }
                    }
                    .font(.caption)
                }
            }
            if importer.isRunning, let current = importer.current {
                Text("Скачиваю «\(current)»…").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else if let last = importer.added.last {
                Text("«\(last)» — на полке").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if let failure = importer.failures.last, !importer.needsLogin {
                Text("Не вышло: \(failure.message)").font(.caption).foregroundStyle(.orange).lineLimit(3)
            }
        }
    }
}
