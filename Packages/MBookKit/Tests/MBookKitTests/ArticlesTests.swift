import Foundation
import MBookDomain
import Testing
@testable import MBookFormatEPUB
@testable import MBookFormats
@testable import MBookLibrary
@testable import MBookOPDS
@testable import MBookSharedUI
@testable import MBookUpdates

/// Подменённый сайт для статей: свой, чтобы не мешать тестам AO3, идущим параллельно.
final class ArticleStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: Data] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let body = Self.routes[url.path]
        let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/html; charset=utf-8"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArticleStub.self]
        return URLSession(configuration: configuration)
    }
}

@Suite("Статьи", .serialized)
struct ArticlesTests {
    static let lorem = "Тесто нужно вымешивать долго, минут десять, пока оно не станет гладким, упругим и не перестанет липнуть к рукам."

    static func paragraphs(_ count: Int, _ prefix: String) -> String {
        (1...count).map { "<p>\(prefix) \($0). \(lorem) \(lorem)</p>" }.joined(separator: "\n")
    }

    /// Блог: шапка с меню, боковая колонка, подвал; метаданные в <meta>.
    static let blog = """
    <!DOCTYPE html><html lang="ru-RU"><head><meta charset="utf-8">
    <title>Как я пёк хлеб дома | Блог Маши</title>
    <meta name="author" content="Маша Иванова">
    <meta property="article:published_time" content="2026-09-01T10:00:00+03:00">
    <meta name="description" content="Про закваску и терпение">
    <script>document.write("<p>скрипт</p>")</script><style>p { color: red }</style>
    </head><body>
    <header class="site-header"><a href="/">Блог Маши</a><nav><ul><li><a href="/">Главная</a></li><li><a href="/about">Обо мне</a></li></ul></nav></header>
    <div class="wrap">
      <article class="post hentry">
        <h1 class="entry-title">Как я пёк хлеб дома</h1>
        <div class="entry-meta">Опубликовано 1 сентября</div>
        <div class="entry-content">
          \(paragraphs(5, "Абзац блога"))
          <blockquote>Хлеб — всему голова, говорила бабушка.</blockquote>
        </div>
      </article>
      <aside class="sidebar"><h3>Рубрики</h3><ul><li><a href="/c/1">Выпечка</a></li><li><a href="/c/2">Путешествия</a></li></ul>
        <p>Подпишитесь на рассылку, и вы узнаете всё первыми, без спама, раз в неделю, обещаю.</p></aside>
    </div>
    <footer><p>© 2026 Маша. Все права защищены, копирование запрещено, но можно по-дружески.</p></footer>
    </body></html>
    """

    /// Новость: меню div'ами, реклама посреди текста, «читайте также», комментарии.
    static let news = """
    <html><head><title>ЦБ снизил ставку — Новости Дня</title>
    <meta property="og:title" content="Центробанк снизил ключевую ставку">
    <meta property="og:site_name" content="Новости Дня"><meta property="og:locale" content="ru_RU">
    </head><body>
    <div class="top-menu"><a href="/politics">Политика</a> <a href="/economy">Экономика</a> <a href="/sport">Спорт</a></div>
    <div id="page"><main>
      <div class="article">
        <h1>Центробанк снизил ключевую ставку</h1>
        <div class="article__info"><span class="article__author">Пётр Петров</span> <time datetime="2026-09-26T12:00:00Z">26 сентября</time></div>
        <div class="article__body">
          \(paragraphs(3, "Абзац новости"))
          <div class="ad-slot"><p>Реклама: купите слона, недорого, с доставкой, в рассрочку и без переплат, прямо сейчас.</p></div>
          \(paragraphs(3, "Продолжение новости"))
          <div class="share-buttons"><a href="#">ВКонтакте</a><a href="#">Телеграм</a></div>
        </div>
      </div>
      <div class="related"><h3>Читайте также</h3><ul><li><a href="/n/1">Другая новость про ставку и инфляцию в стране</a></li>
        <li><a href="/n/2">Ещё одна новость про рубль, доллар и нефть</a></li></ul></div>
      <section id="comments" class="comments">
        <div class="comment"><p>Комментарий: да сколько можно, опять ставка, опять рубль, опять всё не так, как хотелось бы нам всем.</p></div>
        <div class="comment"><p>Комментарий: а я считаю, что правильно, инфляцию надо сдерживать, иначе цены, зарплаты и всё остальное.</p></div>
        <div class="comment"><p>Комментарий: третий комментарий, длинный, с запятыми, чтобы набрать очки, если бы его не вырезали.</p></div>
      </section>
    </main></div>
    <div id="cookie-banner">Мы используем cookie, чтобы всё работало, продолжая, вы соглашаетесь с этим и прочим.</div>
    </body></html>
    """

    /// Страница с картинками: обычная, ленивая, <picture> со srcset, трекер 1×1.
    static let gallery = """
    <html><head><title>Коты на окнах</title><meta property="og:title" content="Коты на окнах"></head><body>
    <article>
      <p>\(lorem) Первый абзац про котов.</p>
      <figure><img src="/img/a.jpg" alt="Кот"><figcaption>Кот на окне</figcaption></figure>
      <p>\(lorem) Второй абзац про котов.</p>
      <img data-src="https://cdn.example.org/b.png" src="data:image/gif;base64,R0lGODlhAQABAAAAACw=" alt="">
      <picture><source srcset="/c-400.webp 400w, /c-800.webp 800w, /c-3000.webp 3000w"><img src="/c-small.jpg"></picture>
      <p>\(lorem) Третий абзац про котов.</p>
      <img src="/pixel.gif" width="1" height="1">
    </article></body></html>
    """

    static func text(_ article: WebArticle) -> String { article.content.collapsedText }

    @Test("Блог: заголовок без названия сайта, автор, дата, текст без меню, колонки и подвала")
    func blogPage() throws {
        let article = try #require(Readability.extract(html: Self.blog, url: URL(string: "https://masha.example/2026/bread")!))
        #expect(article.title == "Как я пёк хлеб дома")
        #expect(article.author == "Маша Иванова")
        #expect(article.day == "2026-09-01")
        #expect(article.language == "ru")
        #expect(article.excerpt == "Про закваску и терпение")
        let text = Self.text(article)
        #expect(text.contains("Абзац блога 1.") && text.contains("Абзац блога 5."))
        #expect(text.contains("всему голова"))
        for junk in ["Главная", "Рубрики", "рассылку", "©", "скрипт", "Опубликовано"] {
            #expect(!text.contains(junk), "лишнее: \(junk)")
        }
        #expect(article.content.descendants(named: "h1").isEmpty, "заголовок не повторяется в тексте")
    }

    @Test("Новость: без меню, рекламы, «читайте также», кнопок и комментариев")
    func newsPage() throws {
        let article = try #require(Readability.extract(html: Self.news, url: URL(string: "https://news.example/economy/rate")!))
        #expect(article.title == "Центробанк снизил ключевую ставку")
        #expect(article.siteName == "Новости Дня")
        #expect(article.author == "Пётр Петров")
        #expect(article.day == "2026-09-26")
        let text = Self.text(article)
        #expect(text.contains("Абзац новости 1.") && text.contains("Продолжение новости 3."))
        for junk in ["Политика", "Реклама", "Читайте также", "Другая новость", "ВКонтакте", "Комментарий", "cookie"] {
            #expect(!text.contains(junk), "лишнее: \(junk)")
        }
    }

    @Test("Картинки: абсолютные адреса, ленивые и srcset, без трекеров и data:")
    func images() throws {
        let article = try #require(Readability.extract(html: Self.gallery, url: URL(string: "https://example.org/posts/cats")!))
        #expect(article.images.map(\.absoluteString) == [
            "https://example.org/img/a.jpg", "https://cdn.example.org/b.png", "https://example.org/c-800.webp",
        ])
        let xhtml = article.xhtml(images: [URL(string: "https://example.org/img/a.jpg")!: "../images/1.jpg"])
        #expect(xhtml.contains(#"<img src="../images/1.jpg" alt="Кот"/>"#))
        #expect(xhtml.contains("<figcaption>Кот на окне</figcaption>"))
        #expect(!xhtml.contains("b.png"), "не скачанная картинка выпадает")
    }

    @Test("Не статья: страница-указатель без текста")
    func notArticle() {
        let html = "<html><body><nav><a href='/a'>A</a></nav><div class='menu'><a href='/b'>B</a></div><p>Коротко.</p></body></html>"
        #expect(Readability.extract(html: html, url: URL(string: "https://x.example")!) == nil)
    }

    static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10, 0x4A, 0x46, 0x49, 0x46, 0, 1])
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D])

    @Test("EPUB статьи: открывается, одна глава, картинки внутри, обложка, файл повторяется байт в байт")
    func epub() async throws {
        let url = URL(string: "https://example.org/posts/cats")!
        let article = try #require(Readability.extract(html: Self.gallery, url: url))
        let images = [URL(string: "https://example.org/img/a.jpg")!: Self.jpeg, URL(string: "https://cdn.example.org/b.png")!: Self.png]
        let data = ArticleBook.epub(article, images: images)
        #expect(data == ArticleBook.epub(article, images: images), "одна статья — один и тот же файл")

        let (document, cover) = try await BookOpener.open(data: data, format: .epub)
        #expect(document.metadata.title == "Коты на окнах")
        #expect(document.spine.count == 1)
        #expect(cover == Self.jpeg)
        let archive = try ZIPArchive(data: data)
        #expect(try archive.data(for: "OEBPS/images/2.png") == Self.png)
        let page = String(decoding: try archive.data(for: "OEBPS/text/1.xhtml"), as: UTF8.self)
        #expect(page.contains(#"<img src="../images/1.jpg""#) && page.contains("https://example.org/posts/cats"))
        let node: DocumentNode = try await document.content(of: document.spine[0])
        #expect(node.plainText.contains("Второй абзац про котов"))
    }

    @Test("Сборник: статьи главами, картинки не путаются")
    func anthology() async throws {
        let first = try #require(Readability.extract(html: Self.gallery, url: URL(string: "https://example.org/posts/cats")!))
        let second = try #require(Readability.extract(html: Self.blog, url: URL(string: "https://masha.example/2026/bread")!))
        let pieces = try [
            #require(ArticleBook.piece(from: ArticleBook.epub(first, images: [URL(string: "https://example.org/img/a.jpg")!: Self.jpeg]))),
            #require(ArticleBook.piece(from: ArticleBook.epub(second, images: [:]))),
        ]
        #expect(pieces.map(\.title) == ["Коты на окнах", "Как я пёк хлеб дома"])
        let data = ArticleBook.anthology(title: "Статьи недели", pieces: pieces)
        let (document, _) = try await BookOpener.open(data: data, format: .epub)
        #expect(document.metadata.title == "Статьи недели")
        #expect(document.spine.count == 2)
        #expect(document.toc.map(\.title) == ["Коты на окнах", "Как я пёк хлеб дома"])
        #expect(document.metadata.authors == ["Маша Иванова"])
        let archive = try ZIPArchive(data: data)
        let page = String(decoding: try archive.data(for: "OEBPS/text/1.xhtml"), as: UTF8.self)
        #expect(page.contains(#"src="../images/1/1.jpg""#))
        #expect(try archive.data(for: "OEBPS/images/1/1.jpg") == Self.jpeg)
        #expect(ArticleBook.piece(from: try Data(contentsOf: CorpusTests.directory.appendingPathComponent("epub-basic.epub"))) == nil,
                "чужой EPUB в сборник не берём")
    }

    @Test("Ссылка на обычную страницу: статья на полке, с источником, в «Статьях», без проверки обновлений")
    func saveFromLink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("articles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        ArticleStub.routes = [
            "/2026/bread": Data(Self.blog.utf8),
            "/book": Data(#"<html><body><p>Скачайте:</p><a href="/b.epub">Книга</a></body></html>"#.utf8),
            "/b.epub": try Data(contentsOf: CorpusTests.directory.appendingPathComponent("epub-basic.epub")),
        ]
        let importer = LinkImporter(session: ArticleStub.session)

        // Страница со ссылкой на книгу — прежний путь, не статья.
        guard case .book(.file(let book, _)) = try await importer.inspect(URL(string: "https://masha.example/book")!) else {
            Issue.record("это книга, не статья"); return
        }
        try? FileManager.default.removeItem(at: book.deletingLastPathComponent())

        let url = URL(string: "https://masha.example/2026/bread")!
        guard case .page(let data, let pageURL) = try await importer.inspect(url) else { Issue.record("ждали страницу"); return }
        UserDefaults.standard.removeObject(forKey: "articles.smartCollectionCreated")
        let saver = ArticleImporter(session: ArticleStub.session)
        guard case .added(let title) = try await saver.save(page: data, url: pageURL, to: store) else { Issue.record("не сохранилась"); return }
        #expect(title == "Как я пёк хлеб дома")
        let record = try #require(await store.books().first)
        #expect(record.isArticle == true && record.sourceURL == url)
        #expect(record.authors == ["Маша Иванова"])
        #expect(!record.checksSource && BookUpdater.due([record]).isEmpty)
        #expect(SmartCollection.Rule.article.matches(record, now: Date()))
        #expect(await store.smartCollections().contains { $0.rules == [.article] })

        guard case .duplicate = try await saver.save(page: data, url: pageURL, to: store) else { Issue.record("повтор — не дубликат"); return }
        #expect(await store.books().count == 1)
    }
}
