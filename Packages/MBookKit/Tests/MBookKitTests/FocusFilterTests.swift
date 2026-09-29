import Foundation
import MBookDomain
import MBookTypeset
@testable import MBookLibrary
import Testing

@Suite("Фильтр режима фокусировки")
struct FocusFilterTests {
    static func book(_ title: String, url: String? = nil, article: Bool = false, added: Double = 1) -> BookRecord {
        var record = ShelfTests.book(title, "Автор", added: added)
        record.sourceURL = url.flatMap(URL.init(string:))
        record.isArticle = article ? true : nil
        return record
    }

    static let paper = book("Бумажная", added: 1)
    static let article = book("Статья", url: "https://example.com/a", article: true, added: 2)
    static let ficbook = book("Фикбук", url: "https://ficbook.net/readfic/1", added: 3)
    static let ao3 = book("АО3", url: "https://archiveofourown.org/works/1", added: 4)
    static let download = book("Из каталога", url: "https://catalog.example/book.epub", added: 5)
    static let all = [paper, article, ficbook, ao3, download]

    func titles(_ filter: FocusFilter) -> [String] { filter.apply(to: Self.all).map(\.title) }

    @Test("Пустой фильтр ничего не скрывает")
    func neutral() {
        #expect(FocusFilter().isNeutral)
        #expect(titles(FocusFilter()) == Self.all.map(\.title))
    }

    @Test("Скрыть статьи, фанфики, загрузки — по отдельности и вместе")
    func hiding() {
        #expect(titles(FocusFilter(hideArticles: true)) == ["Бумажная", "Фикбук", "АО3", "Из каталога"])
        #expect(titles(FocusFilter(hideFanfics: true)) == ["Бумажная", "Статья", "Из каталога"])
        // Загрузки — всё, у чего есть адрес источника, в том числе фанфики и статьи.
        #expect(titles(FocusFilter(hideDownloads: true)) == ["Бумажная"])
        #expect(titles(FocusFilter(hideArticles: true, hideFanfics: true)) == ["Бумажная", "Из каталога"])
    }

    @Test("Фанфик — фикбук и AO3, обычная ссылка — нет")
    func fanfic() {
        #expect(FocusFilter.isFanfic(Self.ficbook) && FocusFilter.isFanfic(Self.ao3))
        #expect(!FocusFilter.isFanfic(Self.download) && !FocusFilter.isFanfic(Self.paper))
    }

    @Test("Полка фокуса: коллекция и умная; ручной отбор важнее; пропавшая полка — вся библиотека")
    func shelf() {
        let collection = BookCollection(name: "Отпуск", bookIDs: [Self.paper.id, Self.download.id])
        let smart = SmartCollection(name: "Статьи", rules: [.article])
        let arrange = { (focus: FocusFilter, filter: Shelf.Filter) in
            focus.arrange(Self.all, sort: .added, filter: filter, collections: [collection], smart: [smart]).map(\.title)
        }
        #expect(arrange(FocusFilter(shelf: .collection(collection.id)), .all) == ["Из каталога", "Бумажная"])
        #expect(arrange(FocusFilter(shelf: .smart(smart.id)), .all) == ["Статья"])
        // Читатель сам выбрал «Не начатые» — фокус не перебивает.
        #expect(arrange(FocusFilter(shelf: .smart(smart.id)), .unread).count == 5)
        #expect(arrange(FocusFilter(shelf: .collection(UUID())), .all).count == 5)
        // Полка и скрытие вместе.
        #expect(arrange(FocusFilter(shelf: .collection(collection.id), hideDownloads: true), .all) == ["Бумажная"])
    }

    @Test("Порядок и поиск работают поверх фильтра, а книги не меняются")
    func sortAndQuery() {
        let focus = FocusFilter(hideArticles: true)
        #expect(focus.arrange(Self.all, sort: .added).map(\.title) == ["Из каталога", "АО3", "Фикбук", "Бумажная"])
        #expect(focus.arrange(Self.all, sort: .added, query: "стать").isEmpty)
        #expect(Self.all.count == 5)
    }

    @Test("Приглушение уведомлений по видам")
    func muting() {
        let focus = FocusFilter(mutedNotices: [.bookUpdates, .inbox])
        #expect(focus.mutes(.bookUpdates) && focus.mutes(.inbox) && !focus.mutes(.subscriptions))
    }

    @Test("Тёмная тема и тёплый оттенок: только представление, настройки книги целы")
    func theme() {
        var settings = ReaderSettings()
        settings.theme = .light
        settings.nightTheme = .dark
        let original = settings.theme
        let focused = settings.focused(by: FocusFilter(forceDark: true, warmth: 0.5))
        #expect(focused.theme == settings.nightTheme && focused.warmth == 0.5)
        #expect(settings.theme == original && settings.warmth == 0)
        #expect(settings.focused(by: nil) == settings)
        #expect(settings.focused(by: FocusFilter(hideArticles: true)) == settings)
        // Свой тёплый оттенок, что теплее, не убавляется.
        settings.warmth = 0.8
        #expect(settings.focused(by: FocusFilter(warmth: 0.3)).warmth == 0.8)
        #expect(FocusFilter(warmth: 7).warmth == 1)
    }

    @Test("Состояние в общем контейнере: запись, чтение, выход из фокуса стирает")
    func store() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("focus-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(FocusFilterStore.load(from: directory) == nil)
        let filter = FocusFilter(shelf: .collection(UUID()), hideFanfics: true, mutedNotices: [.subscriptions], forceDark: true, warmth: 0.4)
        #expect(FocusFilterStore.save(filter, to: directory))
        #expect(!FocusFilterStore.save(filter, to: directory))
        #expect(FocusFilterStore.load(from: directory) == filter)
        // Выключение: система присылает пустой фильтр.
        #expect(FocusFilterStore.save(FocusFilter(), to: directory))
        #expect(FocusFilterStore.load(from: directory) == nil)
    }
}
