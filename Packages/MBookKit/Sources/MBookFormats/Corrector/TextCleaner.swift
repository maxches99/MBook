import Foundation
import MBookDomain

/// Чистка текста по тумблерам (ADR-109): строки, слова и типографика — над деревом
/// документа. Чистая функция от главы: тот же узел, те же тумблеры — тот же результат.
/// Порядок: ошибки распознавания → дореформенная орфография → ё → переносы → типографика
/// (кавычки и тире ставятся по уже исправленным буквам).
public struct TextCleaner: Sendable {
    public let options: TextCleanupOptions
    public let language: String
    public var dictionary: OCRConfusables.Dictionary

    public init(options: TextCleanupOptions, language: String?, dictionary: OCRConfusables.Dictionary = .init()) {
        self.options = options
        self.language = language?.isEmpty == false ? language! : "ru"
        self.dictionary = dictionary
    }

    var prefersCyrillic: Bool {
        ["ru", "uk", "be", "bg", "sr", "kk", "mk"].contains(String(language.lowercased().prefix(2)))
    }

    /// Строка без структуры: название в оглавлении, сноска одной строкой.
    public func clean(text: String, tally: inout CleanupTally) -> String {
        var state = Typography.State()
        return cleanPiece(text, state: &state, tally: &tally, joinHyphens: options.unwrapLines)
    }

    func cleanPiece(_ text: String, state: inout Typography.State, tally: inout CleanupTally, joinHyphens: Bool) -> String {
        var text = text
        if options.ocrFixes { text = OCRConfusables.apply(text, preferCyrillic: prefersCyrillic, dictionary: dictionary, tally: &tally) }
        if options.prereform { text = PrereformOrthography.apply(text, tally: &tally) }
        if options.yo { text = YoDictionary.apply(text, tally: &tally) }
        if joinHyphens { text = LineUnwrapper.joinInnerHyphens(text, frequencies: dictionary.frequencies, tally: &tally) }
        if options.typography { text = Typography.apply(text, language: language, state: &state, tally: &tally) }
        return text
    }

    // MARK: - Дерево

    /// Глава целиком.
    public func clean(_ node: DocumentNode, tally: inout CleanupTally) -> DocumentNode {
        cleanBlock(node, verbatim: false, tally: &tally)
    }

    private static func isLeaf(_ kind: BlockKind) -> Bool {
        switch kind {
        case .paragraph, .heading, .tableCell, .codeBlock: true
        default: false
        }
    }

    private func cleanBlock(_ node: DocumentNode, verbatim: Bool, tally: inout CleanupTally) -> DocumentNode {
        switch node {
        case let .block(kind, attrs, children):
            if kind == .codeBlock { return node }
            // Стихи — без склейки строк и переносов: строка стиха — смысловая.
            let inVerse = verbatim || kind == .poem || kind == .verse
            if Self.isLeaf(kind) || !children.contains(where: Self.isBlock) {
                var state = Typography.State()
                return .block(kind, attrs: attrs, children: cleanInlines(children, state: &state, tally: &tally, joinHyphens: !inVerse))
            }
            // Сначала строки склеиваются в абзацы, потом абзац чистится целиком: кавычка,
            // открытая в одной строке и закрытая в следующей, — одна пара.
            var blocks = children
            if options.unwrapLines, !inVerse { blocks = unwrap(blocks, tally: &tally) }
            return .block(kind, attrs: attrs, children: blocks.map { cleanBlock($0, verbatim: inVerse, tally: &tally) })
        case .text:
            var state = Typography.State()
            return cleanInlines([node], state: &state, tally: &tally, joinHyphens: !verbatim).first ?? node
        default:
            return node
        }
    }

    private static func isBlock(_ node: DocumentNode) -> Bool {
        switch node {
        case .block, .rule, .image: true
        default: false
        }
    }

    private func cleanInlines(_ nodes: [DocumentNode], state: inout Typography.State, tally: inout CleanupTally, joinHyphens: Bool) -> [DocumentNode] {
        nodes.map { node in
            switch node {
            case let .text(string):
                return .text(cleanPiece(string, state: &state, tally: &tally, joinHyphens: joinHyphens && options.unwrapLines))
            case let .inline(kind, children):
                switch kind {
                case .code, .footnote, .anchor:
                    return node
                default:
                    return .inline(kind, children: cleanInlines(children, state: &state, tally: &tally, joinHyphens: joinHyphens))
                }
            case let .block(kind, attrs, children):
                return cleanBlock(.block(kind, attrs: attrs, children: children), verbatim: !joinHyphens, tally: &tally)
            default:
                return node
            }
        }
    }

    // MARK: - Склейка строк

    private static func simpleParagraph(_ node: DocumentNode) -> (attrs: NodeAttributes, children: [DocumentNode])? {
        guard case let .block(.paragraph, attrs, children) = node, attrs.style.alignment != .center,
              !children.contains(where: isBlock) else { return nil }
        return (attrs, children)
    }

    func unwrap(_ blocks: [DocumentNode], tally: inout CleanupTally) -> [DocumentNode] {
        let texts = blocks.map { Self.simpleParagraph($0) != nil ? $0.plainText : nil }
        let lines = texts.compactMap { $0 }
        guard let width = LineUnwrapper.typicalWidth(lines) else { return blocks }
        var result: [DocumentNode] = []
        var index = 0
        while index < blocks.count {
            guard var current = Self.simpleParagraph(blocks[index]), var text = texts[index] else {
                result.append(blocks[index])
                index += 1
                continue
            }
            var next = index + 1
            var lastLine = text
            while next < blocks.count, let following = Self.simpleParagraph(blocks[next]), let nextText = texts[next] {
                // Длина — у последней строки, а не у уже склеенного абзаца.
                let join = LineUnwrapper.join(lastLine, nextText, width: width, frequencies: dictionary.frequencies)
                guard join != .none else { break }
                var children = current.children
                if join == .hyphen {
                    children = Self.droppingTrailingHyphen(children)
                    tally.add(.hyphen, before: String(text.suffix(30)) + "⏎" + String(nextText.prefix(30)),
                              after: String(text.dropLast().suffix(29)) + String(nextText.prefix(30)))
                    text = String(text.trimmingCharacters(in: .whitespaces).dropLast()) + nextText
                } else {
                    children = Self.trimmingTrailingSpace(children) + [.text(" ")]
                    tally.add(.unwrap, before: String(text.suffix(30)) + "⏎" + String(nextText.prefix(30)),
                              after: String(text.suffix(30)) + " " + String(nextText.prefix(30)))
                    text = text.trimmingCharacters(in: .whitespaces) + " " + nextText
                }
                current.children = children + following.children
                lastLine = nextText
                next += 1
            }
            result.append(.block(.paragraph, attrs: current.attrs, children: current.children))
            index = next
        }
        return result
    }

    private static func droppingTrailingHyphen(_ nodes: [DocumentNode]) -> [DocumentNode] {
        var nodes = trimmingTrailingSpace(nodes)
        guard let last = nodes.last else { return nodes }
        switch last {
        case var .text(string):
            if string.last == "-" || string.last == "\u{00AD}" { string.removeLast() }
            nodes[nodes.count - 1] = .text(string)
        case let .inline(kind, children):
            nodes[nodes.count - 1] = .inline(kind, children: droppingTrailingHyphen(children))
        default:
            break
        }
        return nodes
    }

    private static func trimmingTrailingSpace(_ nodes: [DocumentNode]) -> [DocumentNode] {
        var nodes = nodes
        guard let last = nodes.last else { return nodes }
        switch last {
        case let .text(string):
            var trimmed = string
            while trimmed.last == " " || trimmed.last == "\t" { trimmed.removeLast() }
            nodes[nodes.count - 1] = .text(trimmed)
        case let .inline(kind, children):
            nodes[nodes.count - 1] = .inline(kind, children: trimmingTrailingSpace(children))
        default:
            break
        }
        return nodes
    }
}
