import Foundation
import Testing
@testable import MBookFormatEPUB
@testable import MBookFormats
@testable import MBookLibrary
@testable import MBookSharedUI

/// Ответы сайта — маленькие синтетические образцы по мотивам bubble.ru, не копии.
@Suite("Bubble")
struct BubbleTests {
    static let singleJSON = """
    {"data":{"type":"single","id":700,"auth":true,"attributes":{"series_id":28,"name":"Проданная реликвия, часть 1",
    "published_at":"2012-10-16","placement_index":1,"belongs_to_book":false,"single_pages_count":3,"webtoon_pages_count":0,
    "language":"ru","current_page":null},
    "relationships":{"media":{"data":[]},"single_pages":{"data":[
      {"type":"single_page","id":12,"attributes":{"placement_index":2,"full_image":"https://bubble.ru/single-pages/12/full-image","width":1447,"height":2048}},
      {"type":"single_page","id":11,"attributes":{"placement_index":1,"full_image":"https://bubble.ru/single-pages/11/full-image","width":1447,"height":2048}},
      {"type":"single_page","id":13,"attributes":{"placement_index":3,"full_image":"https://bubble.ru/single-pages/13/full-image","width":2893,"height":2048}}
    ]},"webtoon_pages":{"data":[]},"bookmarks":{"data":[]}}}}
    """

    static let webtoonJSON = """
    {"data":{"id":9,"attributes":{"name":"Лента","placement_index":null,"published_at":null,"language":"ru"},
    "relationships":{"single_pages":{"data":[]},"webtoon_pages":{"data":[
      {"attributes":{"placement_index":1,"full_image":"https://bubble.ru/webtoon-pages/1/full-image"}}]}}}}
    """

    static let library = """
    <div class="group-products__item feed-product">
      <a href="https://bubble.ru/product/digital-inok-1" class="group-products__item__images"><img src="x.webp"></a>
      <a href="https://bubble.ru/product/digital-inok-1" class="feed-product__title">
          Инок #1 Проданная реликвия, часть 1
      </a>
      <a href="https://bubble.ru/product/digital-inok-1" class="feed-product__cat-type">Электронный сингл</a>
      <a href="https://bubble.ru/reader/700" class="btn btn--blue btn--bay"><span class="btn__text">Читать</span></a>
    </div>
    <div class="group-products__item feed-product">
      <a href="https://bubble.ru/product/digital-tagar-tom-1-prolog" class="feed-product__title">Тагар. Том 1, пролог</a>
      <a href="https://bubble.ru/reader/1467" class="btn btn--blue btn--bay">Читать</a>
    </div>
    <div class="group-products__item feed-product">
      <a href="https://bubble.ru/product/physical-besoboi" class="feed-product__title">Бесобой (печатный)</a>
    </div>
    """

    static let product = """
    <div class="breadcrumbs"><ol class="breadcrumbs__list nav">
      <li><a href="https://bubble.ru"><span itemprop="name">Главная</span></a></li>
      <li><a href="https://bubble.ru/category/elektronnye-komiksy"><span itemprop="name">Электронные комиксы</span></a></li>
      <li><a href="https://bubble.ru/category/elektronnye-komiksy/inok"><span itemprop="name">Инок</span></a></li>
      <li><span ditemprop="name">Инок #1</span></li>
    </ol></div>
    <h1>Инок #1 Проданная реликвия, часть 1</h1>
    <template x-if="$store.productsStat.inStatArray('inSingles' , [700])">
      <a @click="$jslink('https://bubble.ru/reader/700', '');" class="btn">Читать</a>
    </template>
    <p class="text">Дата выхода: <b>16.10.2011</b></p>
    <div class="tabs-box__body__item text" id="tab1">Андрей — монах &amp; вор.<br>Вторая строка.</div>
    <a href="https://bubble.ru/authors/c" class="author"><div class="author__desc">
      <div class="author__name">Иван Елясов</div>
      <div class="author__position">Колорист</div></div></a>
    <a href="https://bubble.ru/authors/a" class="author"><div class="author__desc">
      <div class="author__name">Артём Габрелянов</div>
      <div class="author__position">
          Сценарист
      </div></div></a>
    <a href="https://bubble.ru/authors/b" class="author"><div class="author__desc">
      <div class="author__name">Эдуард Петрович</div>
      <div class="author__position">Художник</div></div></a>
    <template x-if="$store.productsStat.inStatArray('inSingles' , [1468,1469])">
      <a @click="$jslink('https://bubble.ru/reader/1468', '');">Читать</a>
    </template>
    """

    @Test("Адреса: ридер, товар, вход")
    func addresses() {
        #expect(Bubble.readerID(URL(string: "https://bubble.ru/reader/1467")) == 1467)
        #expect(Bubble.readerID(URL(string: "https://bubble.ru/reader/abc")) == nil)
        #expect(Bubble.readerID(URL(string: "https://example.com/reader/1467")) == nil)
        #expect(Bubble.single(1467).absoluteString == "https://bubble.ru/fetch/singles/1467")
        #expect(Bubble.isProductPage(URL(string: "https://bubble.ru/product/digital-inok-1")))
        #expect(!Bubble.isProductPage(URL(string: "https://bubble.ru/personal/library")))
        #expect(Bubble.asksToLogIn(URL(string: "https://bubble.ru/?openLogin=true&back_url=https://bubble.ru/reader/1467")))
        #expect(!Bubble.asksToLogIn(Bubble.library))
        #expect(Bubble.bookmarks.allSatisfy { Bubble.owns($0.url) })
    }

    @Test("Выпуск: страницы по порядку, номер, год; лента, если книжных страниц нет")
    func single() throws {
        let single = try Bubble.single(json: Data(Self.singleJSON.utf8))
        #expect(single.id == 700)
        #expect(single.name == "Проданная реликвия, часть 1")
        #expect(single.placement == 1)
        #expect(single.year == 2012)
        #expect(single.language == "ru")
        #expect(single.pages.map(\.absoluteString) == [
            "https://bubble.ru/single-pages/11/full-image",
            "https://bubble.ru/single-pages/12/full-image",
            "https://bubble.ru/single-pages/13/full-image",
        ])
        let webtoon = try Bubble.single(json: Data(Self.webtoonJSON.utf8))
        #expect(webtoon.pages.count == 1)
        #expect(webtoon.placement == nil)
        #expect(webtoon.year == nil)
    }

    @Test("Библиотека: полное название и товар у каждого выпуска; печатные — без ридера")
    func library() {
        let items = Bubble.libraryItems(html: Self.library)
        #expect(items == [
            Bubble.LibraryItem(id: 700, title: "Инок #1 Проданная реликвия, часть 1", product: URL(string: "https://bubble.ru/product/digital-inok-1")),
            Bubble.LibraryItem(id: 1467, title: "Тагар. Том 1, пролог", product: URL(string: "https://bubble.ru/product/digital-tagar-tom-1-prolog")),
        ])
        #expect(Bubble.readerIDs(html: Self.library) == [700, 1467])
    }

    @Test("Товар: серия из «крошек», сценарист и художник (не колорист), описание, свои выпуски — не рекомендации")
    func product() {
        let product = Bubble.product(html: Self.product)
        #expect(product.title == "Инок #1 Проданная реликвия, часть 1")
        #expect(product.series == "Инок")
        #expect(product.writers == ["Артём Габрелянов"])
        #expect(product.artists == ["Эдуард Петрович"])
        #expect(product.summary == "Андрей — монах & вор.\nВторая строка.")
        #expect(product.singles == [700])
        #expect(product.year == 2011)
    }

    @Test("CBZ: страницы по порядку, ComicInfo.xml, который читает наш разбор")
    func cbz() throws {
        let single = try Bubble.single(json: Data(Self.singleJSON.utf8))
        let comic = Bubble.Comic(single: single, item: Bubble.libraryItems(html: Self.library).first, product: Bubble.product(html: Self.product))
        #expect(comic.fileName == "Инок #1 Проданная реликвия, часть 1.cbz")
        #expect(comic.issue == 1)
        // Год выпуска важнее даты на странице товара.
        #expect(comic.year == 2012)
        // Номер — только из названия: место в порядке сайта (28) — не он.
        var prologue = single
        prologue.name = "Тагар. Том 1: пролог"
        prologue.placement = 28
        prologue.year = nil
        let tagar = Bubble.Comic(single: prologue, item: nil, product: Bubble.Product(series: "Тагар", year: 2020))
        #expect(tagar.issue == nil)
        #expect(tagar.year == 2020)
        #expect(tagar.fileName == "Тагар. Том 1 пролог.cbz")
        #expect(!tagar.comicInfo.contains("<Number>"))
        let pages = [ArchiveSamples.png(gray: 0.1), ArchiveSamples.png(gray: 0.5), ArchiveSamples.png(gray: 0.9)]
            .map { Bubble.PageImage(data: $0, mimeType: "") }
        let data = Bubble.cbz(comic, pages: pages)
        let archive = try ZIPArchive(data: data)
        #expect(archive.entries.keys.sorted() == ["001.png", "002.png", "003.png", "ComicInfo.xml"])
        let info = ComicInfo(xml: String(decoding: try archive.data(for: "ComicInfo.xml"), as: UTF8.self))
        #expect(info.title == "Инок #1 Проданная реликвия, часть 1")
        #expect(info.series == "Инок")
        #expect(info.number == "1")
        #expect(info.writers == ["Артём Габрелянов"])
        #expect(info.pencillers == ["Эдуард Петрович"])
        #expect(info.summary == "Андрей — монах & вор.\nВторая строка.")
        #expect(info.language == "ru")
        #expect(Bubble.fileExtension(mimeType: "image/webp", data: Data()) == "webp")
        #expect(Bubble.fileExtension(mimeType: "image/jpeg; charset=binary", data: Data()) == "jpg")
    }

    /// Подменённый сайт: вошедший видит библиотеку, свой выпуск и его страницы.
    @MainActor
    static func site(loggedIn: Bool = true, requests: Box<[URL]> = Box([])) -> BubbleImporter.Load {
        let login = URL(string: "https://bubble.ru/?openLogin=true&back_url=https://bubble.ru/personal/library")!
        return { url, _ in
            requests.value.append(url)
            guard loggedIn else { return BubbleResponse(status: 200, mimeType: "text/html", url: login, data: Data("<html>".utf8)) }
            switch url.absoluteString {
            case "https://bubble.ru/fetch/singles/700":
                return BubbleResponse(status: 200, mimeType: "application/json", url: url, data: Data(singleJSON.utf8))
            case "https://bubble.ru/fetch/singles/1468":
                return BubbleResponse(status: 405, mimeType: "application/json", url: url, data: Data(#"{"message":""}"#.utf8))
            case Bubble.library.absoluteString:
                return BubbleResponse(status: 200, mimeType: "text/html", url: url, data: Data(library.utf8))
            case "https://bubble.ru/product/digital-inok-1":
                return BubbleResponse(status: 200, mimeType: "text/html", url: url, data: Data(product.utf8))
            default:
                if url.path.hasPrefix("/single-pages/") {
                    return BubbleResponse(status: 200, mimeType: "image/png", url: url, data: ArchiveSamples.png())
                }
                return BubbleResponse(status: 404, mimeType: "text/html", url: url, data: Data())
            }
        }
    }

    final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    @Test("Свой выпуск — на полку с серией, номером и источником; повтор — без запросов")
    @MainActor
    func importOwned() async throws {
        let store = LibraryStore(root: FormatsTests.root.appendingPathComponent("bubble-\(UUID().uuidString)"))
        let requests = Box<[URL]>([])
        let importer = BubbleImporter(store: store, pause: 0, load: Self.site(requests: requests))
        importer.enqueue([700])
        await importer.finish()
        #expect(importer.failures.isEmpty)
        #expect(importer.added == ["Инок #1 Проданная реликвия, часть 1"])
        let record = try #require(await store.books().first)
        #expect(record.format == .cbz)
        #expect(record.series == "Инок")
        #expect(record.seriesIndex == 1)
        #expect(record.authors == ["Артём Габрелянов", "Эдуард Петрович"])
        #expect(record.sourceURL == Bubble.reader(700))

        requests.value = []
        importer.enqueue([700])
        await importer.finish()
        #expect(importer.skipped == 1)
        #expect(requests.value.isEmpty)
        #expect(await store.books().count == 1)
    }

    @Test("Чужой выпуск — понятная ошибка; без входа очередь останавливается")
    @MainActor
    func notOwnedAndLogin() async throws {
        let store = LibraryStore(root: FormatsTests.root.appendingPathComponent("bubble-\(UUID().uuidString)"))
        let importer = BubbleImporter(store: store, pause: 0, load: Self.site())
        importer.enqueue([1468])
        await importer.finish()
        #expect(importer.failures.map(\.message) == [BubbleError.notOwned.localizedDescription])
        #expect(!importer.needsLogin)

        let guest = BubbleImporter(store: store, pause: 0, load: Self.site(loggedIn: false))
        guest.enqueue([700, 1467])
        await guest.finish()
        #expect(guest.needsLogin)
        #expect(guest.failures.count == 1)
        #expect(guest.queue.isEmpty)
        #expect(await store.books().isEmpty)
    }
}
