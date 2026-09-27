import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookSharedUI

/// Разметка — маленькие синтетические образцы по мотивам страниц сайтов, не копии.
@Suite("Комиксы из общественного достояния")
struct PublicDomainComicsTests {
    static let cbpGuest = """
    <html><head><meta property="og:title" content="The Beyond 26 - Version 2 (Ace Magazines) - Comic Book Plus"></head><body>
    <div class="breadcrumbs" itemscope><span itemprop="itemListElement"><a href="/"><span itemprop="name">Home</span></a></span> >
    <span><a href="/?cid=1507"> <span itemprop="name">Comic Books</span></a></span> >
    <span><a href="/?cid=806"> <span itemprop="name">Ace Magazines</span></a></span> >
    <span><a href="/?cid=863"> <span itemprop="name">The Beyond</span></a></span> >
    <span><span itemprop="name">The Beyond 26 - Version 2</span></span></div>
    <table class="indexcard"><tr><td><h1 class="h1card" itemprop="name">The Beyond 26 - Version 2</h1></td></tr>
    <tr><td class="rightfloatbold">Title</td><td class="leftfloatbold"><table class="mainbody"><tr class="nopadding"><td class="nopadding"><a href="/?cid=863">The Beyond</a></td></tr></table></td></tr>
    <tr><td class="rightfloatbold">Date</td><td class="leftfloatbold"><time itemprop="datePublished" datetime="1954-04"><a href="/?cbplus=yns_5404_0">Apr 1954</a></time> | Lang: English (<span itemprop="inLanguage">en</span>)</td></tr>
    <tr><td class="rightfloatbold">File name</td><td class="leftfloatbold breakall">The_Beyond__26__Ace___1954.04.cbz</td></tr>
    <tr><td class="rightfloatbold">Downloads</td><td class="leftfloatbold"><div class="right"><b>To download files please <a href="/forum/?action=login&amp;cbpqs=dlid%3D97015">Log in</a> or <a href="/forum/?action=register">Register</a></b></div></td></tr>
    <tr><td class="rightfloatbold">Notes</td><td class="leftfloatbold textleft">Cover by Lou Cameron &amp; friends</td></tr>
    </table><a href="/?cbplus=mostdownloads_l_s_0">Top Downloads</a></body></html>
    """

    @Test("Comic Book Plus: страница комикса, метаданные, просьба войти")
    func comicBookPlusGuest() throws {
        let page = try #require(PublicDomainComics.page(html: Self.cbpGuest, url: URL(string: "https://comicbookplus.com/?dlid=97015")!))
        #expect(page.site == .comicBookPlus)
        #expect(page.id == "97015")
        #expect(page.url.absoluteString == "https://comicbookplus.com/?dlid=97015")
        #expect(page.title == "The Beyond 26 - Version 2")
        #expect(page.series == "The Beyond")
        #expect(page.issue == 26)
        #expect(page.publisher == "Ace Magazines")
        #expect(page.year == 1954)
        #expect(page.language == "en")
        #expect(page.notes == "Cover by Lou Cameron & friends")
        #expect(page.downloadURL == nil)
        #expect(page.needsLogin)
        #expect(page.summary == "Ace Magazines, 1954\n\nCover by Lou Cameron & friends")
    }

    @Test("Comic Book Plus: вошедший видит ссылку ?ACT=dl")
    func comicBookPlusLoggedIn() throws {
        let html = Self.cbpGuest.replacingOccurrences(
            of: #"<b>To download files please <a href="/forum/?action=login&amp;cbpqs=dlid%3D97015">Log in</a> or <a href="/forum/?action=register">Register</a></b>"#,
            with: #"<a href="/?ACT=dl&amp;id=97015&amp;symid=97418&amp;sess=abc"><img src="/images/download.png" alt="Download"></a>"#
        )
        let page = try #require(PublicDomainComics.page(html: html, url: URL(string: "https://comicbookplus.com/?dlid=97015")!))
        #expect(page.downloadURL?.absoluteString == "https://comicbookplus.com/?ACT=dl&id=97015&symid=97418&sess=abc")
        #expect(!page.needsLogin)
    }

    static let dcmGuest = """
    <html><body><span class="smallmaintitle">Logged in as: Guest User [ <a href='/login.php'>Log in</a> ]</span>
    <a href='index.php?ACT=topdl&start=0&limit=100'>Top downloads</a>
    <td class="row2"><span class="nav"><b><a href='https://digitalcomicmuseum.com/index.php'>Home</a> <i class='fa fa-arrow-right'></i>
    <a href='https://digitalcomicmuseum.com/index.php?cid=8'>Fox Feature Syndicate</a> <i class='fa fa-arrow-right'></i>
    <a href='https://digitalcomicmuseum.com/index.php?cid=346'>Romeo Tubbs</a> <i class='fa fa-arrow-right'></i>
    <a href='index.php?dlid=10090'>Romeo Tubbs 028</a></b></span></td>
    <div class='tableborder'><div id='banner'><div id='catname'><a href='index.php?dlid=10090'>Romeo Tubbs 028</a></div></div>
    <table><tr class='mainrow'><td width='150'>Filesize:</td><td colspan='2'>28.05 MB</td></tr></table>
    <td><a href='/preview/index.php?did=10411' target='_blank'><img src='/images/preview.gif'/></a></td>
    <td><div align="center"><img src='/images/download_guest.gif'/></div></td></div>
    <div class='tableborder'><div id='banner'><div id='catname'>Description</div></div>
    <table><tr><td><table><tr class='mainrow'>
    <td>Romeo Tubbs 028 July 1950 c2c 36pgs (Fox Feature)<br />2nd of two issues</td>
    </tr></table></td></tr></table></div></body></html>
    """

    @Test("Digital Comic Museum: страница комикса, метаданные, гость")
    func digitalComicMuseumGuest() throws {
        let page = try #require(PublicDomainComics.page(html: Self.dcmGuest, url: URL(string: "https://digitalcomicmuseum.com/index.php?dlid=10090")!))
        #expect(page.site == .digitalComicMuseum)
        #expect(page.title == "Romeo Tubbs 028")
        #expect(page.publisher == "Fox Feature Syndicate")
        #expect(page.series == "Romeo Tubbs")
        #expect(page.issue == 28)
        #expect(page.year == 1950)
        #expect(page.notes == "Romeo Tubbs 028 July 1950 c2c 36pgs (Fox Feature)\n2nd of two issues")
        #expect(page.downloadURL == nil)
        #expect(page.needsLogin)
    }

    /// Вёрстка 2026 года: «крошки» в `div.dcm-bc`, кнопка «Login to Download», справка GCD.
    static let dcmGuest2026 = """
    <header><span class="dcm-userpill"><span>Logged in as:</span>
    <span>Guest User</span>&nbsp;[&nbsp;<a href="/login.php">Log in</a>&nbsp;]</span></header>
    <div class="dcm-bc"><table><tbody><tr><td><b><a href="https://digitalcomicmuseum.com/index.php">Home</a> <i class="fa fa-arrow-right"></i>
    <a href="https://digitalcomicmuseum.com/index.php?cid=271">Canadian Comics</a> <i class="fa fa-arrow-right"></i>
    <a href="https://digitalcomicmuseum.com/index.php?cid=623">Superior</a> <i class="fa fa-arrow-right"></i>
    <a href="index.php?dlid=37524">My Secret 001</a></b></td></tr></tbody></table></div>
    <div id="catname"><a href="index.php?dlid=37524">My Secret 001</a></div>
    <td><a href="/preview/index.php?did=35480" class="dcm-btn-action">Preview Online</a></td>
    <td><span class="dcm-btn-disabled">Login to Download</span></td>
    <div id="catname">Description</div><table><tbody><tr class="mainrow"><td>My Secret 001 (Superior 1949.08)-c2c.cbz</td></tr></tbody></table>
    <table><tr class="mainrow"><td><strong>Issue:</strong> #1<br><strong>Published:</strong> August 1949, <strong>Price:</strong> 0.10 USD</td></tr></table>
    """

    @Test("Digital Comic Museum: вёрстка 2026 года")
    func digitalComicMuseum2026() throws {
        let page = try #require(PublicDomainComics.page(html: Self.dcmGuest2026, url: URL(string: "https://digitalcomicmuseum.com/index.php?dlid=37524")!))
        #expect(page.title == "My Secret 001")
        #expect(page.publisher == "Superior")
        #expect(page.series == "My Secret")
        #expect(page.issue == 1)
        #expect(page.year == 1949)
        #expect(page.needsLogin)
        #expect(page.downloadURL == nil)
    }

    @Test("Digital Comic Museum: ссылка скачивания у вошедшего")
    func digitalComicMuseumLoggedIn() throws {
        let html = Self.dcmGuest
            .replacingOccurrences(of: "Guest User [ <a href='/login.php'>Log in</a> ]", with: "reader")
            .replacingOccurrences(of: "<img src='/images/download_guest.gif'/>",
                                  with: "<a href='index.php?ACT=dl&id=10411&symid=10090'><img src='/images/download.gif'/></a>")
        let page = try #require(PublicDomainComics.page(html: html, url: URL(string: "https://digitalcomicmuseum.com/index.php?dlid=10090")!))
        #expect(page.downloadURL?.absoluteString == "https://digitalcomicmuseum.com/index.php?ACT=dl&id=10411&symid=10090")
        #expect(!page.needsLogin)
    }

    @Test("Не страница комикса: главная, раздел, ссылка скачивания, чужой сайт, шаблон")
    func notAComicPage() {
        let urls = [
            "https://comicbookplus.com/",
            "https://comicbookplus.com/?cid=1507",
            "https://comicbookplus.com/?dlid=CBJdlid",
            "https://comicbookplus.com/?ACT=dl&id=5&dlid=5",
            "https://digitalcomicmuseum.com/index.php?cid=8",
            "https://example.com/?dlid=10090",
        ]
        for url in urls {
            #expect(PublicDomainComics.page(html: Self.cbpGuest, url: URL(string: url)!) == nil, "\(url)")
        }
        #expect(ComicSite.digitalComicMuseum.comicID(URL(string: "https://www.digitalcomicmuseum.com/index.php?dlid=77")!) == "77")
    }

    @Test("Ссылка на файл: прямая, по подписи; вход, форум и чужие сайты — нет")
    func downloadLinks() {
        let base = URL(string: "https://comicbookplus.com/?dlid=1")!
        let direct = #"<a href="/forum/?action=login">Log in</a><a href="https://example.com/x.cbz">x</a><a href="/files/Book%201.cbr">Get</a>"#
        #expect(PublicDomainComics.downloadLink(inHTML: direct, base: base)?.absoluteString == "https://comicbookplus.com/files/Book%201.cbr")
        let labelled = #"<a href="/?cbplus=mostdownloads_l_s_0">Top Downloads</a><a href="/get?id=1">Download this book</a>"#
        #expect(PublicDomainComics.downloadLink(inHTML: labelled, base: base)?.absoluteString == "https://comicbookplus.com/get?id=1")
        let none = #"<a href="/forum/?action=register">Register to download</a><a href="/?cid=6">Comic Strips</a>"#
        #expect(PublicDomainComics.downloadLink(inHTML: none, base: base) == nil)
    }

    @Test("Номер выпуска из названия")
    func issueNumbers() {
        #expect(PublicDomainComics.issueNumber(title: "The Beyond 26 - Version 2", series: "The Beyond") == 26)
        #expect(PublicDomainComics.issueNumber(title: "Four Favorites #12", series: nil) == 12)
        #expect(PublicDomainComics.issueNumber(title: "Romeo Tubbs 028", series: nil) == 28)
        #expect(PublicDomainComics.issueNumber(title: "Ghost Stories 1929", series: nil) == nil)
        #expect(PublicDomainComics.issueNumber(title: "Silberpfeil Piccolo 46 - Flugsand", series: "Silberpfeil im wilden Westen") == 46)
    }

    @Test("Метаданные страницы в запись: пустое заполняется, ComicInfo важнее")
    func applyMetadata() throws {
        let page = try #require(PublicDomainComics.page(html: Self.cbpGuest, url: URL(string: "https://comicbookplus.com/?dlid=97015")!))
        var bare = BookRecord(title: "The_Beyond__26__Ace___1954.04", authors: [], format: .cbz, fileName: "original.cbz",
                              fileSize: 1, contentHash: "h", hasCover: false)
        bare.originalFileName = "The_Beyond__26__Ace___1954.04.cbz"
        let filled = PublicDomainComics.apply(page, to: bare)
        #expect(filled.title == "The Beyond 26 - Version 2")
        #expect(filled.series == "The Beyond")
        #expect(filled.seriesIndex == 26)
        #expect(filled.language == "en")
        #expect(filled.annotation?.hasPrefix("Ace Magazines, 1954") == true)

        let tagged = BookRecord(title: "Out of This World", authors: ["Lou Cameron"], series: "The Beyond", seriesIndex: 26,
                                language: "en", format: .cbz, fileName: "original.cbz", fileSize: 1, contentHash: "h",
                                hasCover: false, annotation: "From ComicInfo")
        let kept = PublicDomainComics.apply(page, to: tagged)
        #expect(kept == tagged)
    }

    @Test("Скачанный CBZ — на полку с метаданными страницы и источником; повтор — дубликат")
    @MainActor
    func importDownloaded() async throws {
        let store = LibraryStore(root: FormatsTests.root.appendingPathComponent("pd-comics-\(UUID().uuidString)"))
        let downloads = ComicDownloads(store: store)
        let page = try #require(PublicDomainComics.page(html: Self.cbpGuest, url: URL(string: "https://comicbookplus.com/?dlid=97015")!))
        let data = try FormatsTests.zip(ComicTests.pages, name: "x.cbz")
        for _ in 0..<2 {
            // Скачивание кладёт файл в свою временную папку; импорт её убирает.
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("comics-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("The_Beyond__26__Ace___1954.04.cbz")
            try data.write(to: file)
            await downloads.importDownloaded(file, page: page, source: page.url)
            #expect(!FileManager.default.fileExists(atPath: folder.path))
        }
        #expect(downloads.failures.isEmpty)
        #expect(downloads.added == ["The Beyond 26 - Version 2"])
        #expect(downloads.skipped == 1)
        let record = try #require(await store.books().first)
        #expect(record.format == .cbz)
        #expect(record.series == "The Beyond")
        #expect(record.seriesIndex == 26)
        #expect(record.sourceURL == page.url)
        #expect(record.annotation?.contains("Ace Magazines, 1954") == true)
    }

    @Test("Поиск: GET у Comic Book Plus, POST формы у Digital Comic Museum")
    func search() throws {
        let cbp = try #require(ComicSite.comicBookPlus.searchRequest("  the beyond "))
        #expect(cbp.url?.absoluteString == "https://comicbookplus.com/search/?q=the%20beyond")
        let dcm = try #require(ComicSite.digitalComicMuseum.searchRequest("Romeo & Tubbs"))
        #expect(dcm.httpMethod == "POST")
        #expect(dcm.httpBody.map { String(decoding: $0, as: UTF8.self) } == "terms=Romeo%20%26%20Tubbs")
        #expect(ComicSite.comicBookPlus.searchRequest("   ") == nil)
        #expect(ComicSite.digitalComicMuseum.bookmarks.allSatisfy { ComicSite.digitalComicMuseum.owns($0.url) })
        #expect(ComicSite.comicBookPlus.bookmarks.allSatisfy { ComicSite.comicBookPlus.owns($0.url) })
    }
}
