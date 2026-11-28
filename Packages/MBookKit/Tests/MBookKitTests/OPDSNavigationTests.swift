import Foundation
import Testing
@testable import MBookOPDS

/// Навигация внутри каталога: грани выдачи, ярлыки фида, подборки, переходы из книги.
@Suite("OPDS: навигация в каталоге")
struct OPDSNavigationTests {
    static let base = URL(string: "https://books.example.org/opds/new")!

    @Test("Atom: грани по группам, выбранная отмечена, счётчик из thr:count")
    func atomFacets() throws {
        let atom = """
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:opds="http://opds-spec.org/2010/catalog" xmlns:thr="http://purl.org/syndication/thread/1.0">
          <title>Новинки</title>
          <link rel="http://opds-spec.org/facet" href="?sort=new" title="Сначала новые" opds:facetGroup="Порядок" opds:activeFacet="true"/>
          <link rel="http://opds-spec.org/facet" href="?sort=popular" title="Популярные" opds:facetGroup="Порядок"/>
          <link rel="http://opds-spec.org/facet" href="?lang=ru" title="Русский" opds:facetGroup="Язык" thr:count="120"/>
          <link rel="http://opds-spec.org/facet" href="?lang=en" title="English" opds:facetGroup="Язык" thr:count="7"/>
          <link rel="http://opds-spec.org/sort/popular" href="/opds/popular" type="application/atom+xml;profile=opds-catalog"/>
          <link rel="http://opds-spec.org/featured" href="/opds/featured" title="Выбор редакции" type="application/atom+xml"/>
          <link rel="http://opds-spec.org/sort/new" href="/opds/new" type="application/atom+xml"/>
        </feed>
        """
        let feed = try OPDSParser.parse(Data(atom.utf8), url: Self.base)
        #expect(feed.facets.map(\.title) == ["Порядок", "Язык"])
        #expect(feed.facets[0].active?.title == "Сначала новые")
        #expect(feed.facets[0].facets[1].url.absoluteString == "https://books.example.org/opds/new?sort=popular")
        #expect(feed.facets[1].active == nil)
        #expect(feed.facets[1].facets.map(\.count) == [120, 7])
        // Ярлык на саму эту страницу не нужен; без подписи — подпись по rel.
        #expect(feed.shortcuts.map(\.title) == ["Популярное", "Выбор редакции"])
    }

    @Test("Atom: книга Флибусты — «Все книги автора» и серии, а не раздел")
    func atomRelated() throws {
        let atom = """
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Новинки</title>
          <entry>
            <title>Мастер алхимии</title>
            <id>tag:book:1</id>
            <author><name>Евтушенко Сергей</name></author>
            <link href="/opds/author/207345" rel="related" type="application/atom+xml" title="Все книги автора Евтушенко Сергей" />
            <link href="/opds/sequencebooks/110915" rel="related" type="application/atom+xml" title="Все книги серии &quot;Мастер алхимии&quot;" />
            <link href="/opds/author/207345" rel="related" type="application/atom+xml" title="Все книги автора Евтушенко Сергей" />
            <link href="/b/1/epub" rel="http://opds-spec.org/acquisition/open-access" type="application/epub+zip" />
            <link href="/b/1" rel="alternate" type="text/html" title="Книга на сайте" />
          </entry>
          <entry>
            <title>Жанры</title>
            <id>tag:genres</id>
            <link href="/opds/genres" type="application/atom+xml;profile=opds-catalog" />
          </entry>
        </feed>
        """
        let feed = try OPDSParser.parse(Data(atom.utf8), url: Self.base)
        let book = feed.entries[0]
        #expect(book.isBook)
        #expect(book.related.map(\.title) == ["Все книги автора Евтушенко Сергей", "Все книги серии \"Мастер алхимии\""])
        #expect(book.related.map(\.kind) == [.author, .series])
        #expect(book.related[0].url.absoluteString == "https://books.example.org/opds/author/207345")
        // У раздела переходов «из книги» нет — он сам переход.
        #expect(feed.entries[1].related.isEmpty)
        #expect(feed.entries[1].navigationURL != nil)
    }

    @Test("Atom: подборки главной по rel=collection")
    func atomCollections() throws {
        let atom = """
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Главная</title>
          <entry>
            <title>Книга 1</title><id>1</id>
            <link href="/groups/fantasy" rel="collection" title="Фантастика"/>
            <link href="/b/1.epub" rel="http://opds-spec.org/acquisition" type="application/epub+zip"/>
          </entry>
        </feed>
        """
        let feed = try OPDSParser.parse(Data(atom.utf8), url: Self.base)
        #expect(feed.entries[0].group == OPDSGroup(title: "Фантастика",
                                                   moreURL: URL(string: "https://books.example.org/groups/fantasy")))
        // Ссылка подборки — не переход из книги.
        #expect(feed.entries[0].related.isEmpty)
    }

    @Test("OPDS 2.0: грани, подборки с «Все», автор и серия со ссылками")
    func opds2() throws {
        let json = """
        {
          "metadata": {"title": "Главная"},
          "links": [
            {"rel": "self", "href": "/opds2/home"},
            {"rel": "http://opds-spec.org/sort/new", "href": "/opds2/new", "title": "Свежее"}
          ],
          "facets": [
            {"metadata": {"title": "Язык"}, "links": [
              {"href": "?lang=ru", "title": "Русский", "rel": "self", "properties": {"numberOfItems": 42}},
              {"href": "?lang=en", "title": "English"}
            ]}
          ],
          "navigation": [{"href": "/opds2/genres", "title": "Жанры"}],
          "groups": [
            {"metadata": {"title": "Популярное"},
             "links": [{"rel": "self", "href": "/opds2/popular"}],
             "publications": [
               {"metadata": {"title": "Дюна",
                             "author": {"name": "Фрэнк Герберт", "links": [{"href": "/opds2/author/9", "type": "application/opds+json"}]},
                             "belongsTo": {"series": [{"name": "Хроники Дюны", "position": 1, "links": [{"href": "/opds2/series/3", "type": "application/opds+json"}]}]}},
                "links": [{"rel": "http://opds-spec.org/acquisition", "href": "/b/dune.epub", "type": "application/epub+zip"}]}
             ]}
          ]
        }
        """
        let feed = try OPDSParser.parse(Data(json.utf8), url: URL(string: "https://books.example.org/opds2/home")!)
        #expect(feed.shortcuts.map(\.title) == ["Свежее"])
        #expect(feed.facets.first?.title == "Язык")
        #expect(feed.facets.first?.active?.count == 42)
        #expect(feed.entries.count == 2)
        #expect(feed.entries[0].group == nil)
        let dune = feed.entries[1]
        #expect(dune.group == OPDSGroup(title: "Популярное", moreURL: URL(string: "https://books.example.org/opds2/popular")))
        #expect(dune.related.map(\.kind) == [.author, .series])
        #expect(dune.related.map(\.url.path) == ["/opds2/author/9", "/opds2/series/3"])
    }
}
