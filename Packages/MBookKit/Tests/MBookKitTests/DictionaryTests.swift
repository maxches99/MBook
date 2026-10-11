import CLibArchive
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import MBookDictionary
@testable import MBookSharedUI
@testable import MBookTransfer

/// Маленькие синтетические словари — собираются прямо в тесте: настоящие словари
/// несвободны, а форматы описаны открыто.
enum DictionaryFixtures {
    static func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mbook-dict-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// StarDict: слова → статьи; `.idx` по порядку StarDict (как в файле — без учёта регистра).
    static func starDict(
        name: String, articles: [(String, String)], sameTypeSequence: String? = "m", synonyms: [(String, Int)] = [],
        offsetBits: Int = 32, lang: String? = nil, in directory: URL, base: String? = nil, dictZip: Bool = false
    ) throws -> [URL] {
        let base = base ?? name
        var dict = Data()
        var idx = Data()
        for (word, article) in articles {
            let offset = dict.count
            var body = Data()
            if sameTypeSequence == nil {
                body.append(UInt8(ascii: "m"))
                body.append(contentsOf: Array(article.utf8))
                body.append(0)
            } else {
                body.append(contentsOf: Array(article.utf8))
            }
            dict.append(body)
            idx.append(contentsOf: Array(word.utf8))
            idx.append(0)
            if offsetBits == 64 { idx.append(contentsOf: be64(UInt64(offset))) } else { idx.append(contentsOf: be32(UInt32(offset))) }
            idx.append(contentsOf: be32(UInt32(body.count)))
        }
        var ifo = "StarDict's dict ifo file\nversion=2.4.2\nbookname=\(name)\nwordcount=\(articles.count)\nidxfilesize=\(idx.count)\n"
        if let sameTypeSequence { ifo += "sametypesequence=\(sameTypeSequence)\n" }
        if offsetBits == 64 { ifo += "idxoffsetbits=64\n" }
        if let lang { ifo += "lang=\(lang)\n" }
        var urls: [URL] = []
        if !synonyms.isEmpty {
            ifo += "synwordcount=\(synonyms.count)\n"
            var syn = Data()
            for (word, index) in synonyms {
                syn.append(contentsOf: Array(word.utf8))
                syn.append(0)
                syn.append(contentsOf: be32(UInt32(index)))
            }
            let url = directory.appendingPathComponent("\(base).syn")
            try syn.write(to: url)
            urls.append(url)
        }
        let ifoURL = directory.appendingPathComponent("\(base).ifo")
        try Data(ifo.utf8).write(to: ifoURL)
        let idxURL = directory.appendingPathComponent("\(base).idx")
        try idx.write(to: idxURL)
        let dictURL = directory.appendingPathComponent(dictZip ? "\(base).dict.dz" : "\(base).dict")
        try (dictZip ? DictZipReader.compress(dict, chunkLength: 64) : dict).write(to: dictURL)
        return [ifoURL, idxURL, dictURL] + urls
    }

    static func be32(_ value: UInt32) -> [UInt8] { [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
    static func be64(_ value: UInt64) -> [UInt8] { be32(UInt32(value >> 32)) + be32(UInt32(value & 0xFFFF_FFFF)) }

    static func utf16LE(_ text: String) -> Data {
        var data = Data([0xFF, 0xFE])
        for unit in text.utf16 { data.append(UInt8(unit & 0xFF)); data.append(UInt8(unit >> 8)) }
        return data
    }

    static let dslText = """
    #NAME "Тестовый англо-русский"
    #INDEX_LANGUAGE "English"
    #CONTENTS_LANGUAGE "Russian"

    {{ комментарий в начале }}
    run
    \t[m0][b]run[/b] [t]\\[rʌn\\][/t] [p]гл.[/p]
    \t[m1]1) [trn]бежать[/trn], [trn]бегать[/trn]
    \t[m2][ex][lang id=1033]to ~ fast[/lang] — быстро бежать[/ex]
    \t[m1]2) [trn]управлять[/trn] [com](делом)[/com] {{скрыто}}
    \t[m1]см. также [ref]sprint[/ref] и <<jog>>
    \t[s]run.wav[/s]

    colo(u)r
    hue
    \t[m1][trn]цвет[/trn]

    {to }go
    \t[m1][trn]идти[/trn]
    \t@ go on
    \t[m1][trn]продолжать[/trn]

    sprint
    \t[m1][trn]рывок[/trn], [i]спринт[/i]
    """

    /// Простая запись tar через libarchive (как в ArchiveTests).
    static func tar(_ files: [(String, Data)]) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var used = 0
        guard let archive = archive_write_new() else { throw DictionaryError.unreadable("tar") }
        defer { archive_write_free(archive) }
        archive_write_set_format_ustar(archive)
        archive_write_open_memory(archive, &buffer, buffer.count, &used)
        for (name, data) in files {
            let entry = archive_entry_new()
            archive_entry_set_pathname_utf8(entry, name)
            archive_entry_set_size(entry, Int64(data.count))
            archive_entry_set_filetype(entry, UInt32(AE_IFREG))
            archive_entry_set_perm(entry, 0o644)
            archive_write_header(archive, entry)
            _ = data.withUnsafeBytes { archive_write_data(archive, $0.baseAddress, data.count) }
            archive_entry_free(entry)
        }
        archive_write_close(archive)
        return Data(buffer.prefix(used))
    }
}

@Suite("Офлайн-словари: StarDict и DSL")
struct DictionaryTests {
    let noLemma: WordForms.Lemmatizer = { _, _ in nil }

    @Test("Ключ: без регистра, ё = е, без ударения и лишних пробелов, й остаётся")
    func keyFolding() {
        #expect(DictionaryKey.fold("Ёлка") == "елка")
        #expect(DictionaryKey.fold("е\u{0308}лка") == "елка")
        #expect(DictionaryKey.fold("моло\u{0301}ко") == "молоко")
        #expect(DictionaryKey.fold("  New   York ") == "new york")
        #expect(DictionaryKey.fold("Йод") == "йод")
    }

    @Test("Индекс: двоичный поиск, омонимы, начало слова, кириллица")
    func indexReadWrite() throws {
        let dir = DictionaryFixtures.temporaryDirectory()
        let url = dir.appendingPathComponent("i.mbdx")
        let items = ["яблоко", "Ёж", "ёж", "ежевика", "apple", "Apple", "application", "zebra", "ель"].enumerated().map {
            DictionaryIndex.Item(headword: $0.element, offset: UInt64($0.offset * 10), length: 5)
        }
        let count = try DictionaryIndex.write(items, to: url)
        #expect(count == 9)
        let index = try DictionaryIndex(url: url)
        #expect(index.find("ЕЖ").map(\.headword) == ["Ёж", "ёж"])
        #expect(index.find("apple").count == 2)
        #expect(index.find("ябл").isEmpty)
        #expect(index.prefix("app").map(\.headword) == ["apple", "Apple", "application"])
        #expect(index.prefix("еж").map(\.headword) == ["Ёж", "ёж", "ежевика"])
        #expect(index.find("zebra").first?.offset == 70)
        // Повтор: тот же ключ на ту же статью — одна запись.
        let again = try DictionaryIndex.write(items + [items[0]], to: url)
        #expect(again == 9)
    }

    @Test("dictzip: чтение с любого места равно исходному; gzip распаковывается потоком")
    func dictZipRandomAccess() throws {
        let dir = DictionaryFixtures.temporaryDirectory()
        var original = Data()
        for i in 0..<20_000 { original.append(contentsOf: Array("строка \(i);".utf8)) }
        let packed = try DictZipReader.compress(original, chunkLength: 4096)
        let url = dir.appendingPathComponent("a.dict.dz")
        try packed.write(to: url)
        let reader = try #require(try DictZipReader(url: url))
        #expect(reader.chunkLength == 4096)
        for (offset, length) in [(0, 10), (4090, 20), (100_000, 9000), (original.count - 5, 5)] {
            #expect(try reader.read(offset: offset, length: length) == original.subdata(in: offset..<offset + length))
        }
        let out = dir.appendingPathComponent("a.dict")
        try GZip.inflate(file: url, to: out)
        #expect(try Data(contentsOf: out) == original)
        #expect(try GZip.inflate(packed) == original)
    }

    @Test("StarDict: импорт, синонимы, dictzip, формы слова, HTML-статьи")
    func starDictImport() async throws {
        let source = DictionaryFixtures.temporaryDirectory()
        let files = try DictionaryFixtures.starDict(
            name: "Test En-Ru",
            articles: [("cat", "кошка\nкот"), ("run", "бежать"), ("sprint", "рывок"), ("Big", "большой")],
            synonyms: [("kitty", 0)], in: source, dictZip: true
        )
        let shelf = DictionaryShelf(directory: DictionaryFixtures.temporaryDirectory(), lemmatizer: noLemma)
        let report = await shelf.importFiles(files)
        #expect(report.failures.isEmpty)
        let added = try #require(report.added.first)
        #expect(added.name == "Test En-Ru")
        #expect(added.sourceLanguage == "en" && added.targetLanguage == "ru")
        #expect(added.dataFile == "data.dict.dz")
        #expect(added.entryCount == 5)

        let cat = await shelf.lookup("Cat")
        #expect(cat.articles.first?.text.plainText == "кошка\nкот")
        #expect(cat.form == nil)
        let kitty = await shelf.lookup("kitty")
        #expect(kitty.articles.first?.headword == "cat")
        let running = await shelf.lookup("running")
        #expect(running.form == "run")
        #expect(running.articles.first?.text.plainText == "бежать")
        #expect(await shelf.lookup("bigger").articles.first?.headword == "Big")
        let none = await shelf.lookup("spr")
        #expect(none.articles.isEmpty)
        #expect(none.suggestions == ["sprint"])

        // Повторный импорт — «уже установлен».
        let second = await shelf.importFiles(files)
        #expect(second.added.isEmpty && second.duplicates == ["Test En-Ru"])

        // HTML-статьи, 64-битные смещения, без sametypesequence.
        let html = try DictionaryFixtures.starDict(
            name: "HTML", articles: [("word", "<b>слово</b> &amp; <i>речь</i><br>см. <a href=\"bword://talk\">talk</a>")],
            sameTypeSequence: "h", offsetBits: 64, in: source
        )
        _ = await shelf.importFiles(html)
        let article = try #require(await shelf.lookup("word").articles.first { $0.dictionaryName == "HTML" })
        #expect(article.text.paragraphs.count == 2)
        #expect(article.text.paragraphs[0].spans.first == ArticleText.Span(text: "слово", style: .bold))
        #expect(article.text.paragraphs[0].text == "слово & речь")
        #expect(article.text.links == ["talk"])

        let plain = try DictionaryFixtures.starDict(name: "Plain", articles: [("dog", "собака")], sameTypeSequence: nil, in: source)
        _ = await shelf.importFiles(plain)
        #expect(await shelf.lookup("dog").articles.first?.text.plainText == "собака")
    }

    @Test("StarDict по частям: .ifo ждёт .idx и .dict, потом словарь собирается")
    func starDictStaging() async throws {
        let source = DictionaryFixtures.temporaryDirectory()
        let files = try DictionaryFixtures.starDict(name: "Parts", articles: [("a", "б")], in: source)
        let shelf = DictionaryShelf(directory: DictionaryFixtures.temporaryDirectory(), lemmatizer: noLemma)
        let first = await shelf.importFiles([files[0]])
        #expect(first.added.isEmpty)
        #expect(first.waiting.count == 1)
        #expect(first.waiting[0].contains(".idx") && first.waiting[0].contains(".dict"))
        let second = await shelf.importFiles(Array(files[1...]))
        #expect(second.added.map(\.name) == ["Parts"])
        #expect(await shelf.lookup("A").articles.count == 1)
    }

    @Test("StarDict в tar: распаковка libarchive, служебные файлы мимо")
    func starDictInArchive() async throws {
        let source = DictionaryFixtures.temporaryDirectory()
        let files = try DictionaryFixtures.starDict(name: "Packed", articles: [("sun", "солнце")], in: source)
        let tar = try DictionaryFixtures.tar(files.map { ("packed/\($0.lastPathComponent)", try Data(contentsOf: $0)) }
            + [("__MACOSX/packed/._Packed.ifo", Data([1, 2, 3]))])
        let url = source.appendingPathComponent("packed.tar")
        try tar.write(to: url)
        #expect(DictionaryFiles.isDictionaryFile(url))
        let shelf = DictionaryShelf(directory: DictionaryFixtures.temporaryDirectory(), lemmatizer: noLemma)
        let report = await shelf.importFiles([url])
        #expect(report.added.map(\.name) == ["Packed"])
        #expect(await shelf.lookup("sun").articles.first?.text.plainText == "солнце")

        let notDictionary = source.appendingPathComponent("book.tar")
        try DictionaryFixtures.tar([("book.fb2", Data("<x/>".utf8))]).write(to: notDictionary)
        #expect(!DictionaryFiles.isDictionaryFile(notDictionary))
    }

    @Test("DSL: UTF-16LE, заголовок, несколько заголовков, {}, (), комментарии, разметка")
    func dslImport() async throws {
        let source = DictionaryFixtures.temporaryDirectory()
        let url = source.appendingPathComponent("EnRu.dsl")
        try DictionaryFixtures.utf16LE(DictionaryFixtures.dslText.replacingOccurrences(of: "\n", with: "\r\n")).write(to: url)
        let shelf = DictionaryShelf(directory: DictionaryFixtures.temporaryDirectory(), lemmatizer: noLemma)
        let report = await shelf.importFiles([url])
        #expect(report.failures.isEmpty)
        let info = try #require(report.added.first)
        #expect(info.name == "Тестовый англо-русский")
        #expect(info.sourceLanguage == "en" && info.targetLanguage == "ru")

        let run = try #require(await shelf.lookup("run").articles.first)
        let paragraphs = run.text.paragraphs
        #expect(paragraphs[0].text == "run [rʌn] гл.")
        #expect(paragraphs[0].spans[0].style.contains(.bold))
        #expect(paragraphs[0].spans.contains { $0.role == .transcription && $0.text == "[rʌn]" })
        #expect(paragraphs[0].spans.contains { $0.role == .label && $0.text == "гл." })
        #expect(paragraphs[1].indent == 1)
        #expect(paragraphs[2].indent == 2)
        #expect(paragraphs[2].text == "to run fast — быстро бежать")
        #expect(paragraphs[2].spans.allSatisfy { $0.role == .example })
        #expect(paragraphs[3].text == "2) управлять (делом)")
        #expect(run.text.links == ["sprint", "jog"])
        #expect(!run.text.plainText.contains("wav"))
        #expect(!run.text.plainText.contains("скрыто"))
        #expect(run.text.summary() == "бежать; бегать; управлять")

        // Несколько заголовков и необязательная часть.
        for word in ["color", "colour", "hue"] {
            #expect(await shelf.lookup(word).articles.first?.text.plainText == "цвет", "\(word)")
        }
        #expect(await shelf.lookup("colour").articles.first?.headword == "colo(u)r")
        // {} показывается, но не ищется.
        let go = try #require(await shelf.lookup("go").articles.first)
        #expect(go.headword == "to go")
        #expect(go.text.paragraphs.contains { $0.text == "go on" && $0.spans[0].style.contains(.bold) })
        #expect(await shelf.lookup("go on").articles.first?.headword == "go on")
        #expect(await shelf.lookup("to go").articles.isEmpty)
    }

    @Test("DSL: UTF-8 без BOM и .dsl.dz")
    func dslEncodings() async throws {
        let source = DictionaryFixtures.temporaryDirectory()
        let text = "#NAME \"Мини\"\n#INDEX_LANGUAGE \"Russian\"\n#CONTENTS_LANGUAGE \"English\"\n\nкошка\n\t[trn]cat[/trn]\nНаташа\n\t[trn]Natasha[/trn]\nчитать\n\t[trn]to read[/trn]\n"
        let dz = source.appendingPathComponent("mini.dsl.dz")
        try DictZipReader.compress(Data(text.utf8), chunkLength: 32).write(to: dz)
        let shelf = DictionaryShelf(directory: DictionaryFixtures.temporaryDirectory(), lemmatizer: noLemma)
        let report = await shelf.importFiles([dz])
        #expect(report.added.first?.sourceLanguage == "ru")
        #expect(report.added.first?.targetLanguage == "en")
        #expect(await shelf.lookup("Кошка").articles.first?.text.plainText == "cat")
        // Основа имени из «Кто это?»: «Наташу» → «Наташа»; глагол — по правилам.
        let natasha = await shelf.lookup("Наташу")
        #expect(natasha.form == "наташа")
        #expect(natasha.articles.first?.text.plainText == "Natasha")
        #expect(await shelf.lookup("читает").form == "читать")
        #expect(await shelf.lookup("читали").articles.first?.text.summary() == "to read")
    }

    @Test("Лемма системы идёт раньше правил")
    func systemLemmaFirst() async throws {
        let source = DictionaryFixtures.temporaryDirectory()
        let files = try DictionaryFixtures.starDict(name: "L", articles: [("go", "идти"), ("went", "прош. от go")], in: source)
        let shelf = DictionaryShelf(directory: DictionaryFixtures.temporaryDirectory(), lemmatizer: { word, _ in word == "goes" ? "go" : nil })
        _ = await shelf.importFiles(files)
        #expect(await shelf.lookup("goes").form == "go")
        #expect(await shelf.lookup("went").form == nil)
    }

    @Test("Язык книги: сначала словари её языка, остальные — запасом; порядок и выключение")
    func languageSelectionAndOrder() async throws {
        let source = DictionaryFixtures.temporaryDirectory()
        let enRu = try DictionaryFixtures.starDict(name: "EnRu", articles: [("dom", "en-ru статья"), ("cat", "кошка")], lang: "en-ru", in: source)
        let ruEn = try DictionaryFixtures.starDict(name: "RuEn", articles: [("dom", "ru-en статья"), ("кот", "cat")], lang: "ru-en", in: source)
        let any = try DictionaryFixtures.starDict(name: "Other", articles: [("dom", "другой")], lang: "de-fr", in: source)
        let shelf = DictionaryShelf(directory: DictionaryFixtures.temporaryDirectory(), lemmatizer: noLemma)
        _ = await shelf.importFiles(enRu + ruEn + any)
        let ids = await shelf.dictionaries().map(\.id)
        #expect(await shelf.dictionaries().map(\.name) == ["EnRu", "RuEn", "Other"])

        #expect(await shelf.lookup("dom", language: "ru-RU").articles.map(\.dictionaryName) == ["RuEn"])
        #expect(await shelf.lookup("dom", language: "en").articles.map(\.dictionaryName) == ["EnRu"])
        #expect(await shelf.lookup("dom", language: nil).articles.map(\.dictionaryName) == ["EnRu", "RuEn", "Other"])
        // В словарях языка книги нет — ищем в остальных.
        #expect(await shelf.lookup("cat", language: "ru").articles.map(\.dictionaryName) == ["EnRu"])

        try await shelf.reorder([ids[2], ids[0]])
        #expect(await shelf.dictionaries().map(\.name) == ["Other", "EnRu", "RuEn"])
        try await shelf.setEnabled(ids[0], false)
        try await shelf.setMatchesBookLanguage(false)
        #expect(await shelf.lookup("dom", language: "ru").articles.map(\.dictionaryName) == ["Other", "RuEn"])

        // Реестр переживает перезапуск; удаление убирает папку.
        let reopened = DictionaryShelf(directory: shelf.directory, lemmatizer: noLemma)
        #expect(await reopened.dictionaries().map(\.name) == ["Other", "EnRu", "RuEn"])
        #expect(await reopened.matchesBookLanguage == false)
        try await reopened.delete(ids[1])
        #expect(!FileManager.default.fileExists(atPath: shelf.directory.appendingPathComponent(ids[1].uuidString).path))
        #expect(DictionaryShelf.installed(in: shelf.directory).dictionaries.count == 2)
    }

    @Test("XDXF и Pango: перевод, пример, транскрипция, ссылка kref")
    func tagMarkup() {
        let xdxf = TagMarkup.render("<k>cat</k>\n<tr>kæt</tr>\n<abr>n.</abr> <dtrn>кошка</dtrn>\n<ex>a black cat</ex> см. <kref>kitten</kref>", collapsesWhitespace: false)
        #expect(xdxf.paragraphs.map(\.text) == ["cat", "[kæt]", "n. кошка", "a black cat см. kitten"])
        #expect(xdxf.links == ["kitten"])
        #expect(xdxf.summary() == "кошка")
        #expect(xdxf.paragraphs[3].spans[0].role == .example)
        let entities = TagMarkup.render("a&nbsp;&lt;b&gt; &#1078; &#x436; <script>x()</script>", collapsesWhitespace: true)
        #expect(entities.plainText == "a\u{00A0}<b> ж ж")
        #expect(TagMarkup.link(from: "https://example.com") == nil)
        #expect(TagMarkup.link(from: "bword://New%20York") == "New York")
    }

    @Test("Части словаря по имени файла и основа имени")
    func fileNames() {
        #expect(DictionaryFiles.part(of: "Mueller7.dict.dz") == .dictDz)
        #expect(DictionaryFiles.part(of: "a.idx.gz") == .idxGz)
        #expect(DictionaryFiles.part(of: "En-Ru.DSL.dz") == .dslDz)
        #expect(DictionaryFiles.part(of: "book.fb2") == nil)
        #expect(DictionaryFiles.baseName("Mueller7.dict.dz") == "Mueller7")
        #expect(DictionaryFiles.isAbbreviations("LingvoUniversal_abrv.dsl"))
        #expect(!DictionaryFiles.isArchive(URL(fileURLWithPath: "/x/a.dsl.dz")))
        #expect(DictionaryFiles.isArchive(URL(fileURLWithPath: "/x/a.tar.gz")))
    }

    @Test("Сводка для словарика: переводы или начало текста по словам")
    func summary() {
        let text = ArticleText(paragraphs: [.init(spans: [.init(text: String(repeating: "слово ", count: 100))])])
        let summary = text.summary(limit: 40)
        #expect(summary.hasSuffix("…"))
        #expect(summary.count <= 41)
        #expect(!summary.contains("сл…"))
    }

    @Test("Пути импорта: «Поделиться» узнаёт словарь по имени, Wi-Fi принимает части и архивы")
    func intakePaths() throws {
        let data = UTType.data.identifier
        #expect(ShareIntake.type(among: [data], suggestedName: "Mueller7.dict.dz")?.kind == .dictionary)
        #expect(ShareIntake.type(among: [UTType.plainText.identifier], suggestedName: "EnRu.dsl")?.kind == .dictionary)
        #expect(ShareIntake.type(among: ["org.gnu.gnu-zip-tar-archive", data], suggestedName: "stardict-mueller.tar.gz")?.kind == .dictionary)
        #expect(ShareIntake.type(among: [UTType.zip.identifier], suggestedName: "book.fb2.zip")?.kind == .book)
        let loaded = URL(fileURLWithPath: "/tmp/ABC123.dz")
        #expect(ShareIntake.inboxName(for: loaded, kind: .dictionary, suggestedName: "Mueller7.dict.dz") == "Mueller7.dict.dz")
        #expect(TransferSecurity.isAcceptedBook("Mueller7.idx"))
        #expect(TransferSecurity.isAcceptedBook("EnRu.dsl.dz"))
        #expect(TransferSecurity.isAcceptedBook("dict.tar.bz2"))
        #expect(!TransferSecurity.isAcceptedBook("notes.exe"))
        var report = DictionaryImportReport()
        report.waiting = ["x"]
        #expect(TransferLibrary.dictionaryResult(report) == .imported(title: "часть словаря — ждёт остальных файлов"))
        report.failures = ["плохо"]
        report.waiting = []
        #expect(TransferLibrary.dictionaryResult(report) == .failed(message: "плохо"))
    }
}
