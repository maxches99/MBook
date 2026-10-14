import CoreGraphics
import Foundation

/// Кусок строки PDF одним шрифтом.
public struct ReflowRun: Sendable, Equatable {
    public var text: String
    public var size: Double
    public var bold: Bool
    public var italic: Bool

    public init(text: String, size: Double, bold: Bool = false, italic: Bool = false) {
        self.text = text
        self.size = size
        self.bold = bold
        self.italic = italic
    }
}

/// Строка страницы: текст кусками и рамка в пунктах, начало — левый верхний угол
/// страницы (так удобнее читать сверху вниз).
public struct ReflowLine: Sendable, Equatable {
    public var runs: [ReflowRun]
    public var rect: CGRect
    /// Строка кончается переносом без дефиса в тексте (OCR уже склеил «ули-/це»).
    public var joinsNext: Bool

    public init(runs: [ReflowRun], rect: CGRect, joinsNext: Bool = false) {
        self.runs = runs
        self.rect = rect
        self.joinsNext = joinsNext
    }

    public init(_ text: String, rect: CGRect, size: Double, bold: Bool = false, italic: Bool = false) {
        self.init(runs: [ReflowRun(text: text, size: size, bold: bold, italic: italic)], rect: rect)
    }

    public var text: String { runs.map(\.text).joined() }

    /// Кегль строки: самый «весомый» по числу знаков.
    public var size: Double {
        var weights: [Double: Int] = [:]
        for run in runs where !run.text.trimmingCharacters(in: .whitespaces).isEmpty { weights[run.size, default: 0] += run.text.count }
        return weights.max { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }?.key ?? runs.first?.size ?? 0
    }

    public var isBold: Bool {
        let letters = runs.filter { $0.text.contains(where: \.isLetter) }
        return !letters.isEmpty && letters.allSatisfy(\.bold)
    }
}

/// Страница PDF для вёрстки: строки, картинки и размер.
public struct ReflowPage: Sendable {
    public var index: Int
    public var size: CGSize
    public var lines: [ReflowLine]
    /// Области картинок, в пунктах от левого верхнего угла.
    public var images: [CGRect]
    /// У страницы нет текста вовсе (скан без распознавания): она ляжет картинкой целиком.
    public var isBlank: Bool { lines.isEmpty }

    public init(index: Int, size: CGSize, lines: [ReflowLine], images: [CGRect] = []) {
        self.index = index
        self.size = size
        self.lines = lines
        self.images = images
    }
}

/// PDF «вашей вёрсткой» (ADR-109): главы из блоков, сноски, места страниц. Хранится в
/// кэше по хешу файла: собирать заново толстую книгу при каждом открытии дорого.
public struct ReflowBook: Codable, Sendable, Equatable {
    public static let version = 1

    public struct Span: Codable, Sendable, Equatable {
        public var text: String
        public var bold = false
        public var italic = false
        /// Ссылка на сноску: id в `notes`, текст — её знак.
        public var note: String?
        /// Якорь без текста: начало страницы PDF (`pdf-page-N`).
        public var anchor: String?

        public init(text: String, bold: Bool = false, italic: Bool = false, note: String? = nil, anchor: String? = nil) {
            self.text = text
            self.bold = bold
            self.italic = italic
            self.note = note
            self.anchor = anchor
        }
    }

    public enum Block: Codable, Sendable, Equatable {
        case paragraph([Span])
        case heading(level: Int, spans: [Span])
        /// Область страницы картинкой: картинка, формула или таблица, которые не разобрать.
        case image(page: Int, x: Double, y: Double, width: Double, height: Double, anchors: [String])

        public var text: String {
            switch self {
            case let .paragraph(spans), let .heading(_, spans): spans.map(\.text).joined()
            case .image: ""
            }
        }
    }

    public struct Chapter: Codable, Sendable, Equatable {
        public var title: String
        public var blocks: [Block]
        /// В оглавлении ли: продолжение длинной главы — нет.
        public var listed = true

        public init(title: String, blocks: [Block], listed: Bool = true) {
            self.title = title
            self.blocks = blocks
            self.listed = listed
        }
    }

    public var version = ReflowBook.version
    public var pageCount: Int
    public var chapters: [Chapter]
    public var notes: [String: [Span]]

    public init(pageCount: Int, chapters: [Chapter], notes: [String: [Span]]) {
        self.pageCount = pageCount
        self.chapters = chapters
        self.notes = notes
    }

    public static func pageAnchor(_ page: Int) -> String { "pdf-page-\(page)" }

    /// Номер страницы по якорю.
    public static func page(ofAnchor anchor: String) -> Int? {
        guard anchor.hasPrefix("pdf-page-") else { return nil }
        return Int(anchor.dropFirst("pdf-page-".count))
    }

    /// Плоский текст книги — для проверок.
    public var plainText: String {
        chapters.flatMap(\.blocks).map(\.text).joined(separator: "\n")
    }
}
