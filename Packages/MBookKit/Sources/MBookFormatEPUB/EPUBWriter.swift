import Foundation

/// Сборка небольшого EPUB 3: статья с сайта, сборник статей. Всё хранится без
/// сжатия — текст статьи весит килобайты, а картинки уже сжаты; зато писатель ZIP
/// укладывается в сотню строк. Время в архиве фиксированное: одна и та же статья
/// даёт один и тот же файл, и полка узнаёт её как дубликат.
public struct EPUBWriter: Sendable {
    public struct Chapter: Sendable {
        public var title: String
        /// Содержимое `<body>` — готовый XHTML.
        public var body: String

        public init(title: String, body: String) {
            self.title = title
            self.body = body
        }
    }

    public struct Resource: Sendable {
        /// Путь относительно папки книги, например `images/1.jpg`.
        public var path: String
        public var data: Data
        public var mediaType: String

        public init(path: String, data: Data, mediaType: String) {
            self.path = path
            self.data = data
            self.mediaType = mediaType
        }
    }

    public var identifier: String
    public var title: String
    public var authors: [String] = []
    public var language: String = "ru"
    /// Дата публикации (`YYYY-MM-DD` или ISO 8601).
    public var date: String?
    public var publisher: String?
    public var source: URL?
    public var description: String?
    public var chapters: [Chapter] = []
    public var resources: [Resource] = []
    /// Путь картинки-обложки среди `resources`.
    public var coverPath: String?
    public var stylesheet: String = EPUBWriter.defaultStylesheet

    public init(identifier: String, title: String) {
        self.identifier = identifier
        self.title = title
    }

    public static let defaultStylesheet = """
    img { max-width: 100%; }
    figure { margin: 1em 0; }
    figcaption { font-size: 0.85em; }
    p.byline, p.source { font-size: 0.85em; text-indent: 0; }
    """

    /// Файлы глав: `text/1.xhtml`, `text/2.xhtml`…
    public static func chapterPath(_ index: Int) -> String { "text/\(index + 1).xhtml" }

    public func data() -> Data {
        var zip = ZIPWriter()
        zip.add("mimetype", Data("application/epub+zip".utf8))
        zip.add("META-INF/container.xml", Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
        <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        </container>
        """.utf8))
        zip.add("OEBPS/content.opf", Data(package().utf8))
        zip.add("OEBPS/nav.xhtml", Data(navigation().utf8))
        zip.add("OEBPS/style.css", Data(stylesheet.utf8))
        for (index, chapter) in chapters.enumerated() {
            zip.add("OEBPS/" + Self.chapterPath(index), Data(page(chapter).utf8))
        }
        for resource in resources { zip.add("OEBPS/" + resource.path, resource.data) }
        return zip.finish()
    }

    func package() -> String {
        var metadata = [
            "<dc:identifier id=\"id\">\(Self.escape(identifier))</dc:identifier>",
            "<dc:title>\(Self.escape(title))</dc:title>",
            "<dc:language>\(Self.escape(language))</dc:language>",
        ]
        metadata += authors.map { "<dc:creator>\(Self.escape($0))</dc:creator>" }
        if let date { metadata.append("<dc:date>\(Self.escape(date))</dc:date>") }
        if let publisher { metadata.append("<dc:publisher>\(Self.escape(publisher))</dc:publisher>") }
        if let source { metadata.append("<dc:source>\(Self.escape(source.absoluteString))</dc:source>") }
        if let description { metadata.append("<dc:description>\(Self.escape(description))</dc:description>") }
        if let coverPath, let index = resources.firstIndex(where: { $0.path == coverPath }) {
            metadata.append("<meta name=\"cover\" content=\"res\(index)\"/>")
        }
        var manifest = [
            #"<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#,
            #"<item id="css" href="style.css" media-type="text/css"/>"#,
        ]
        manifest += chapters.indices.map {
            // Глава с формулами объявляет MathML, как требует EPUB 3.
            let math = chapters[$0].body.contains("<math") ? " properties=\"mathml\"" : ""
            return "<item id=\"c\($0 + 1)\" href=\"\(Self.chapterPath($0))\" media-type=\"application/xhtml+xml\"\(math)/>"
        }
        manifest += resources.enumerated().map { index, resource in
            let cover = resource.path == coverPath ? " properties=\"cover-image\"" : ""
            return "<item id=\"res\(index)\" href=\"\(Self.escape(resource.path))\" media-type=\"\(resource.mediaType)\"\(cover)/>"
        }
        let spine = chapters.indices.map { "<itemref idref=\"c\($0 + 1)\"/>" }
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
        <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \(metadata.joined(separator: "\n"))
        </metadata>
        <manifest>
        \(manifest.joined(separator: "\n"))
        </manifest>
        <spine>
        \(spine.joined(separator: "\n"))
        </spine>
        </package>
        """
    }

    func navigation() -> String {
        let items = chapters.enumerated().map { index, chapter in
            "<li><a href=\"\(Self.chapterPath(index))\">\(Self.escape(chapter.title))</a></li>"
        }
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <head><meta charset="utf-8"/><title>\(Self.escape(title))</title></head>
        <body><nav epub:type="toc" id="toc"><ol>
        \(items.joined(separator: "\n"))
        </ol></nav></body>
        </html>
        """
    }

    func page(_ chapter: Chapter) -> String {
        // Сноски EPUB 3 (`epub:type`) — с объявленным пространством имён; у статей без
        // сносок файл тот же, что раньше, и полка узнаёт их как дубликаты.
        let epubNamespace = chapter.body.contains("epub:") ? " xmlns:epub=\"http://www.idpf.org/2007/ops\"" : ""
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml"\(epubNamespace) xml:lang="\(Self.escape(language))" lang="\(Self.escape(language))">
        <head><meta charset="utf-8"/><title>\(Self.escape(chapter.title))</title>
        <link rel="stylesheet" type="text/css" href="../style.css"/></head>
        <body>
        \(chapter.body)
        </body>
        </html>
        """
    }

    /// Экранирование для текста и значений атрибутов XML.
    public static func escape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for character in text {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            default: result.append(character)
            }
        }
        return result
    }
}

/// ZIP без сжатия (метод 0): локальные заголовки, центральный каталог, конец.
/// Годится и для CBZ: картинки уже сжаты.
public struct ZIPWriter {
    private var output = Data()
    private var central = Data()
    private var count = 0

    public init() {}

    public mutating func add(_ name: String, _ data: Data) {
        let nameBytes = Data(name.utf8)
        let crc = CRC32.checksum(data)
        let offset = UInt32(output.count)
        // Время 1980-01-01 00:00: архив зависит только от содержимого.
        let time: UInt16 = 0
        let date: UInt16 = (0 << 9) | (1 << 5) | 1

        output.append(le32: 0x0403_4B50)
        output.append(le16: 20)
        output.append(le16: 0x0800)  // имена в UTF-8
        output.append(le16: 0)
        output.append(le16: time)
        output.append(le16: date)
        output.append(le32: crc)
        output.append(le32: UInt32(data.count))
        output.append(le32: UInt32(data.count))
        output.append(le16: UInt16(nameBytes.count))
        output.append(le16: 0)
        output.append(nameBytes)
        output.append(data)

        central.append(le32: 0x0201_4B50)
        central.append(le16: 20)
        central.append(le16: 20)
        central.append(le16: 0x0800)
        central.append(le16: 0)
        central.append(le16: time)
        central.append(le16: date)
        central.append(le32: crc)
        central.append(le32: UInt32(data.count))
        central.append(le32: UInt32(data.count))
        central.append(le16: UInt16(nameBytes.count))
        central.append(le16: 0)
        central.append(le16: 0)
        central.append(le16: 0)
        central.append(le16: 0)
        central.append(le32: 0)
        central.append(le32: offset)
        central.append(nameBytes)
        count += 1
    }

    public mutating func finish() -> Data {
        let start = UInt32(output.count)
        output.append(central)
        output.append(le32: 0x0605_4B50)
        output.append(le16: 0)
        output.append(le16: 0)
        output.append(le16: UInt16(count))
        output.append(le16: UInt16(count))
        output.append(le32: UInt32(central.count))
        output.append(le32: start)
        output.append(le16: 0)
        return output
    }
}

public enum CRC32 {
    static let table: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    public static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}

extension Data {
    fileprivate mutating func append(le16 value: UInt16) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func append(le32 value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
