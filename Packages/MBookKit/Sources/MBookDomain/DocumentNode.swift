import CoreGraphics
import Foundation

/// Нормализованное дерево документа: единственное представление, с которым работают
/// вёрстка и UI. EPUB и FB2 сводятся к нему в парсерах (см. ARCHITECTURE §2).
public indirect enum DocumentNode: Sendable, Equatable {
    case text(String)
    case block(BlockKind, attrs: NodeAttributes, children: [DocumentNode])
    case inline(InlineKind, children: [DocumentNode])
    case image(ResourceRef, alt: String?, intrinsicSize: CGSize?)
    case rule
    /// Формула MathML (ADR-073): в строке или отдельным абзацем — решает `display`.
    case math(MathFormula)
}

public enum BlockKind: Sendable, Equatable {
    case paragraph
    case heading(level: Int)
    case blockquote
    case epigraph
    case poem
    case verse
    case list(ordered: Bool)
    case listItem
    case codeBlock
    case figure
    case section(id: String?)
    /// Таблица: дети — строки (`tableRow`), у строк — ячейки (`tableCell`).
    case table
    case tableRow
    case tableCell(header: Bool)
}

public enum InlineKind: Sendable, Equatable {
    case emphasis, strong, strikethrough, code, subscriptText, superscriptText
    /// Подчёркнутое: `<u>`, `<ins>`, `text-decoration: underline`.
    case underline
    case link(target: LinkTarget)
    /// Сноска: раскрывается поповером, не уводит со страницы.
    case footnote(id: String)
    /// Якорь внутри абзаца (`<a id>`, `<span id>`): цель для ссылок, сам текста не несёт.
    case anchor(id: String)
    /// Капитель из оформления книги (`font-variant: small-caps`, ADR-105): строчные
    /// капителью, а с `all` (`all-small-caps`) — и прописные.
    case smallCaps(all: Bool)
    /// Кегль фрагмента относительно окружающего текста (`<span style="font-size: 0.8em">`):
    /// мелкий шрифт помет, крупный — выделений. У индексов и буквиц свой размер.
    case fontScale(Double)
}

public enum LinkTarget: Sendable, Hashable {
    /// Цель внутри книги в формате документа: у EPUB — «путь» или «путь#якорь»,
    /// у FB2 — id элемента. Разрешается через `BookDocument.resolveLink`.
    case internalAnchor(String)
    case external(URL)
}

/// Куда ведёт внутренняя ссылка: глава и, если есть, якорь в ней.
public struct LinkLocation: Sendable, Hashable {
    public let spineIndex: Int
    public let anchor: String?

    public init(spineIndex: Int, anchor: String?) {
        self.spineIndex = spineIndex
        self.anchor = anchor
    }
}

/// Ссылка на ресурс внутри книги: путь в распакованном EPUB либо id FB2 <binary>.
public struct ResourceRef: Sendable, Hashable {
    public let identifier: String
    public init(_ identifier: String) { self.identifier = identifier }
}

public struct NodeAttributes: Sendable, Equatable {
    public var id: String?
    public var style: ComputedStyle
    public var lang: String?

    public init(id: String? = nil, style: ComputedStyle = ComputedStyle(), lang: String? = nil) {
        self.id = id
        self.style = style
        self.lang = lang
    }

    public static let none = NodeAttributes()
}

extension DocumentNode {
    /// Плоский текст поддерева — для прогресса, поиска и VoiceOver.
    public var plainText: String {
        switch self {
        case .text(let string):
            return string
        case .block(_, _, let children), .inline(_, let children):
            return children.map(\.plainText).joined()
        case .image(_, let alt, _):
            return alt ?? ""
        case .rule:
            return "\n"
        case .math(let formula):
            return formula.text
        }
    }
}
