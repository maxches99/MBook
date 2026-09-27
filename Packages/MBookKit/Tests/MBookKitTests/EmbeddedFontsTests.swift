import CoreText
import CryptoKit
import Foundation
import MBookDomain
@testable import MBookFormatEPUB
@testable import MBookTypeset
import MBookXML
import Testing

/// Встроенные шрифты EPUB: обфускация IDPF и Adobe, `@font-face`, `font-family`
/// в каскаде и в вёрстке. Шрифт — системный Monaco: в git бинарные шрифты не кладём.
/// Хранилище шрифтов общее на процесс — сьют последовательный.
@Suite("Встроенные шрифты EPUB", .serialized)
struct EmbeddedFontsTests {
    static let fontURL = URL(fileURLWithPath: "/System/Library/Fonts/Monaco.ttf")
    static let uuid = "urn:uuid:0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0"

    static func font() throws -> Data { try Data(contentsOf: fontURL) }

    // MARK: - Обфускация

    @Test("IDPF: ключ — SHA-1 идентификатора без пробелов, перемешаны ровно 1040 байт")
    func idpf() throws {
        let original = try Self.font()
        let key = FontObfuscation.idpfKey(uniqueIdentifier: " \(Self.uuid)\n\t")
        #expect(key == Array(Insecure.SHA1.hash(data: Data(Self.uuid.utf8))))
        #expect(key.count == 20)

        let obfuscated = FontObfuscation.apply(original, key: key, length: FontObfuscation.Algorithm.idpf.length)
        #expect(obfuscated.count == original.count)
        #expect(obfuscated.prefix(1040) != original.prefix(1040))
        #expect(obfuscated.dropFirst(1040) == original.dropFirst(1040))
        // Первый байт — XOR с первым байтом ключа, 21-й — снова с первым.
        #expect(obfuscated[0] == original[0] ^ key[0])
        #expect(obfuscated[20] == original[20] ^ key[0])
        // Перемешанный файл — не шрифт, после обратного XOR — байт в байт исходный.
        #expect(CTFontManagerCreateFontDescriptorFromData(obfuscated as CFData) == nil)
        #expect(FontObfuscation.apply(obfuscated, key: key, length: 1040) == original)
    }

    @Test("Adobe: ключ — 16 байт UUID, перемешаны ровно 1024 байта")
    func adobe() throws {
        let original = try Self.font()
        let key = try #require(FontObfuscation.adobeKey(identifier: Self.uuid))
        #expect(key == [0x0f, 0x1e, 0x2d, 0x3c, 0x4b, 0x5a, 0x69, 0x78, 0x87, 0x96, 0xa5, 0xb4, 0xc3, 0xd2, 0xe1, 0xf0])
        #expect(FontObfuscation.adobeKey(identifier: "calibre:1234") == nil)

        let obfuscated = FontObfuscation.apply(original, key: key, length: FontObfuscation.Algorithm.adobe.length)
        #expect(obfuscated.prefix(1024) != original.prefix(1024))
        #expect(obfuscated[1024] == original[1024])
        #expect(obfuscated[16] == original[16] ^ key[0])
        #expect(FontObfuscation.apply(obfuscated, key: key, length: 1024) == original)
    }

    @Test("Короткий файл перемешан целиком, без выхода за границу")
    func shortFile() {
        let data = Data([1, 2, 3])
        let key: [UInt8] = [0xff, 0x0f]
        #expect(FontObfuscation.apply(data, key: key, length: 1040) == Data([0xfe, 0x0d, 0xfc]))
    }

    @Test("Обфускация — не DRM, неизвестный алгоритм — DRM")
    func drm() throws {
        let font = try Self.font()
        for algorithm in [FontObfuscation.Algorithm.idpf, .adobe] {
            let data = try Self.epub(font: font, algorithm: algorithm)
            let document = try EPUBDocument(data: data)
            #expect(!document.metadata.isDRMProtected)
        }
        let drm = try Self.epub(font: font, algorithm: .idpf,
                                algorithmURI: "http://www.w3.org/2001/04/xmlenc#aes128-cbc")
        #expect(throws: BookError.self) { try EPUBDocument(data: drm) }
    }

    // MARK: - Книга целиком

    @Test("EPUB: шрифт открывается обоими алгоритмами, регистрируется и снимается с документом", arguments: [
        FontObfuscation.Algorithm.idpf, .adobe,
    ])
    func book(algorithm: FontObfuscation.Algorithm) async throws {
        let font = try Self.font()
        let data = try Self.epub(font: font, algorithm: algorithm)
        var key: String?
        do {
            let document = try EPUBDocument(data: data)
            // В архиве лежит перемешанный файл, наружу отдаётся настоящий.
            #expect(document.file(at: "OEBPS/fonts/book.ttf") == font)
            #expect(try await document.resource(ResourceRef("OEBPS/fonts/book.ttf")) == font)

            let node = try await document.content(of: document.spine[0])
            guard case .block(_, let attrs, let children) = node,
                  case .embedded(let faces)? = attrs.style.fontFamily else {
                Issue.record("у body нет шрифта книги: \(node)")
                return
            }
            #expect(faces.count == 2)
            let regular = try #require(faces.first { !$0.italic })
            let descriptor = try #require(EmbeddedFontStore.shared.descriptor(for: regular.key))
            let created = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
            #expect(CTFontCopyFamilyName(created) as String == "Monaco")
            key = regular.key

            // Абзац с `font-family: serif` — родовое семейство; с неизвестным — шрифт читателя.
            let styles = children.compactMap { child -> BookFontFamily?? in
                guard case .block(.paragraph, let attrs, _) = child else { return nil }
                return .some(attrs.style.fontFamily)
            }
            #expect(styles == [nil, .serif, .reader])

            // Вёрстка: «как в книге» — шрифт книги, иначе — гарнитура читателя.
            #expect(Self.family(of: node, settings: ReaderSettings()) == "Monaco")
            #expect(Self.family(of: node, settings: ReaderSettings(bookFonts: false)) == "Georgia")
            #expect(Self.family(of: node, settings: ReaderSettings(respectBookStyles: false)) == "Georgia")
        }
        let registered = try #require(key)
        #expect(!EmbeddedFontStore.shared.contains(registered))
    }

    @Test("Вёрстка: родовые семейства — системные, «читателя» — гарнитура из настроек")
    func typesetGeneric() {
        func paragraph(_ family: BookFontFamily?) -> DocumentNode {
            var attrs = NodeAttributes()
            attrs.style.fontFamily = family
            return .block(.paragraph, attrs: attrs, children: [.text("Текст")])
        }
        let settings = ReaderSettings(fontFamily: "Palatino", bookFonts: true)
        #expect(Self.family(of: paragraph(.serif), settings: settings) == "Times New Roman")
        #expect(Self.family(of: paragraph(.sansSerif), settings: settings) == "Helvetica Neue")
        #expect(Self.family(of: paragraph(.monospace), settings: settings) == "Menlo")
        #expect(Self.family(of: paragraph(.reader), settings: settings) == "Palatino")
        #expect(Self.family(of: paragraph(nil), settings: settings) == "Palatino")
        // Незарегистрированный встроенный шрифт (книга закрыта) — тоже гарнитура читателя.
        let missing = BookFontFamily.embedded([EmbeddedFontFace(key: "нет-такого", bold: false, italic: false)])
        #expect(Self.family(of: paragraph(missing), settings: settings) == "Palatino")
    }

    // MARK: - CSS

    @Test("@font-face: семейство, начертание, путь от файла CSS; data: и без src — мимо")
    func fontFace() {
        let css = """
        @font-face { font-family: "Book Serif"; src: url("../fonts/Regular.otf") format("opentype"), local(X); }
        @font-face { font-family: 'Book Serif'; font-weight: 700; font-style: italic;
                     src: url(../fonts/Bold%20Italic.otf); }
        @font-face { font-family: Inline; src: url(data:font/otf;base64,AAAA) }
        @font-face { font-family: NoSource }
        p { font-family: "Book Serif", serif }
        """
        let sheet = StyleSheet(css: css, directory: "OEBPS/css")
        #expect(sheet.fontFaces == [
            StyleSheet.FontFace(family: "book serif", bold: false, italic: false, path: "OEBPS/fonts/Regular.otf"),
            StyleSheet.FontFace(family: "book serif", bold: true, italic: true, path: "OEBPS/fonts/Bold Italic.otf"),
        ])
        #expect(sheet.resolve(StyleSheetTests.element("<p>x</p>")).fontFamilies == ["book serif", "serif"])
    }

    @Test("font-family в каскаде: специфичность, инлайновый style, сокращённый font")
    func cascade() {
        let css = """
        p { font-family: Georgia, serif }
        .mono { font-family: "Courier New", monospace !important }
        p.plain { font-family: inherit }
        h1 { font: bold 1.5em/1.2 'Helvetica Neue', sans-serif }
        """
        let sheet = StyleSheet(css: css)
        #expect(sheet.resolve(StyleSheetTests.element("<p>x</p>")).fontFamilies == ["georgia", "serif"])
        #expect(sheet.resolve(StyleSheetTests.element("<p class=\"mono\">x</p>")).fontFamilies == ["courier new", "monospace"])
        // `inherit` — не семейство: правило гарнитуру не меняет, остаётся от `p`.
        #expect(sheet.resolve(StyleSheetTests.element("<p class=\"plain\">x</p>")).fontFamilies == ["georgia", "serif"])
        #expect(sheet.resolve(StyleSheetTests.element("<h1>x</h1>")).fontFamilies == ["helvetica neue", "sans-serif"])
        #expect(sheet.resolve(StyleSheetTests.element("<div>x</div>")).fontFamilies == nil)

        let html = """
        <html><body>
        <p>Родовое</p>
        <p style="font-family: 'Unknown Face'">Неизвестное</p>
        <div class="mono"><p>Вложенный</p></div>
        </body></html>
        """
        let document = XMLReader.parse(html)
        let body = document.firstDescendant(named: "body")!
        let node = XHTMLNodeBuilder.build(body, filePath: "c.xhtml", styles: sheet)
        guard case .block(_, _, let children) = node else { return }
        var families: [BookFontFamily?] = []
        func collect(_ nodes: [DocumentNode]) {
            for node in nodes {
                guard case .block(let kind, let attrs, let inner) = node else { continue }
                families.append(attrs.style.fontFamily)
                if kind != .paragraph { collect(inner) }
            }
        }
        collect(children)
        // Georgia не встроена в книгу — берётся следующее, родовое `serif`.
        // Неизвестное без запасного — шрифт читателя. Секция `.mono` — моноширинный,
        // вложенный абзац получает своё правило `p`.
        #expect(families == [.serif, .reader, .monospace, .serif])
    }

    // MARK: - Настройки

    @Test("Настройки: старые без ключа — «как в книге» только у гарнитуры по умолчанию; подпись макета")
    func settings() throws {
        let decoder = JSONDecoder()
        let chosen = try decoder.decode(ReaderSettings.self, from: Data(#"{"fontFamily":"Palatino"}"#.utf8))
        #expect(!chosen.bookFonts)
        let untouched = try decoder.decode(ReaderSettings.self, from: Data(#"{"fontFamily":"Georgia"}"#.utf8))
        #expect(untouched.bookFonts)
        let roundTrip = try decoder.decode(ReaderSettings.self, from: JSONEncoder().encode(ReaderSettings(bookFonts: false)))
        #expect(!roundTrip.bookFonts)

        let size = CGSize(width: 320, height: 480)
        #expect(ReaderSettings(bookFonts: true).layoutSignature(columnSize: size)
            != ReaderSettings(bookFonts: false).layoutSignature(columnSize: size))
        // Без оформления книги шрифты книги ни на что не влияют — кэш общий.
        #expect(ReaderSettings(respectBookStyles: false, bookFonts: true).layoutSignature(columnSize: size)
            == ReaderSettings(respectBookStyles: false, bookFonts: false).layoutSignature(columnSize: size))
        #expect(ReaderSettings(bookFonts: true).layout != ReaderSettings(bookFonts: false).layout)
    }

    // MARK: - Помощники

    /// Семейство шрифта первого символа сверстанной главы.
    static func family(of node: DocumentNode, settings: ReaderSettings) -> String? {
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 320, columnHeight: 480
        ))
        guard chapter.attributed.length > 0 else { return nil }
        let value = chapter.attributed.attribute(NSAttributedString.Key(kCTFontAttributeName as String), at: 0, effectiveRange: nil)
        guard let value else { return nil }
        return CTFontCopyFamilyName(value as! CTFont) as String
    }

    /// EPUB с одним обфусцированным шрифтом, двумя `@font-face` на него (прямое и
    /// курсив — курсив тем же файлом) и абзацами с разными `font-family`.
    static func epub(font: Data, algorithm: FontObfuscation.Algorithm, algorithmURI: String? = nil) throws -> Data {
        let identifier = "  \(uuid)  "
        let key: [UInt8] = switch algorithm {
        case .idpf: FontObfuscation.idpfKey(uniqueIdentifier: identifier)
        case .adobe: FontObfuscation.adobeKey(identifier: uuid)!
        }
        let obfuscated = FontObfuscation.apply(font, key: key, length: algorithm.length)
        // У Adobe unique-identifier бывает и не UUID: ключ берётся из `urn:uuid`.
        let uniqueID = algorithm == .adobe ? "isbn" : "uid"
        let files: [String: Data] = [
            "mimetype": Data("application/epub+zip".utf8),
            "META-INF/container.xml": Data("""
            <?xml version="1.0"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """.utf8),
            "META-INF/encryption.xml": Data("""
            <?xml version="1.0"?>
            <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
              <enc:EncryptedData>
                <enc:EncryptionMethod Algorithm="\(algorithmURI ?? algorithm.uri)"/>
                <enc:CipherData><enc:CipherReference URI="OEBPS/fonts/book.ttf"/></enc:CipherData>
              </enc:EncryptedData>
            </encryption>
            """.utf8),
            "OEBPS/content.opf": Data("""
            <?xml version="1.0"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="\(uniqueID)">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="isbn">978-5-00000-000-0</dc:identifier>
                <dc:identifier id="uid">\(identifier)</dc:identifier>
                <dc:title>Шрифты</dc:title>
                <dc:language>ru</dc:language>
              </metadata>
              <manifest>
                <item id="c1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
                <item id="css" href="css/style.css" media-type="text/css"/>
                <item id="font" href="fonts/book.ttf" media-type="font/ttf"/>
              </manifest>
              <spine><itemref idref="c1"/></spine>
            </package>
            """.utf8),
            "OEBPS/css/style.css": Data("""
            @font-face { font-family: "Book"; src: url(../fonts/book.ttf); }
            @font-face { font-family: "Book"; font-style: italic; src: url(../fonts/book.ttf); }
            body { font-family: "Book", serif; margin: 5% }
            .generic { font-family: serif }
            .unknown { font-family: "Nowhere Sans" }
            """.utf8),
            "OEBPS/text/ch1.xhtml": Data("""
            <?xml version="1.0"?>
            <html xmlns="http://www.w3.org/1999/xhtml"><head>
            <link rel="stylesheet" type="text/css" href="../css/style.css"/>
            </head><body>
            <p>Текст шрифтом книги.</p>
            <p class="generic">Родовое семейство.</p>
            <p class="unknown">Неизвестное семейство.</p>
            </body></html>
            """.utf8),
            "OEBPS/fonts/book.ttf": obfuscated,
        ]
        return try FormatsTests.zip(files, name: "fonts-\(UUID().uuidString).epub")
    }
}
