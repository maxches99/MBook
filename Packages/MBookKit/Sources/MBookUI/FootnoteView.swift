#if canImport(UIKit)
import MBookDomain
import MBookTypeset
import SwiftUI
import UIKit

/// Текст сноски в поповере: тем же шрифтом и в той же теме, что и страница,
/// чтобы не выглядело вставкой из другого приложения.
struct FootnoteView: View {
    let label: String
    let content: AttributedString?
    let settings: ReaderSettings

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(label.isEmpty ? String(localized: "Сноска") : String(localized: "Сноска \(label)"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(cgColor: settings.theme.foreground).opacity(0.6))
                    .textCase(.uppercase)
                if let content {
                    Text(content)
                        .font(FootnoteView.font(settings))
                        .foregroundStyle(Color(cgColor: settings.theme.foreground))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                } else {
                    Text("Текст сноски в книге не найден.")
                        .font(.body.italic())
                        .foregroundStyle(Color(cgColor: settings.theme.foreground).opacity(0.7))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .background(Color(cgColor: settings.theme.background))
        .accessibilityElement(children: .combine)
    }

    static func font(_ settings: ReaderSettings) -> Font {
        .custom(settings.fontFamily, size: settings.fontSize * 0.85)
    }

    static func uiFont(_ settings: ReaderSettings) -> UIFont {
        UIFont(name: settings.fontFamily, size: settings.fontSize * 0.85)
            ?? .systemFont(ofSize: settings.fontSize * 0.85)
    }
}

/// `DocumentNode` сноски → текст для SwiftUI. Заголовок сноски FB2 — обычно
/// тот же номер, что уже стоит в шапке поповера, поэтому он пропускается.
enum FootnoteText {
    static func build(_ node: DocumentNode, label: String) -> AttributedString {
        var paragraphs: [AttributedString] = []
        collect(node, into: &paragraphs, label: label)
        var result = AttributedString()
        for (index, paragraph) in paragraphs.enumerated() {
            if index > 0 { result += AttributedString("\n") }
            result += paragraph
        }
        return result
    }

    private static func collect(_ node: DocumentNode, into paragraphs: inout [AttributedString], label: String) {
        switch node {
        case .block(.heading, _, let children):
            let text = TextNormalizer.normalize(children.map(\.plainText).joined()).trimmed
            let bare = text.trimmingCharacters(in: CharacterSet(charactersIn: "[]() .*"))
            if bare.isEmpty || bare == label { return }
            var heading = AttributedString(text)
            heading.inlinePresentationIntent = .stronglyEmphasized
            paragraphs.append(heading)
        case .block(.section, _, let children), .block(.blockquote, _, let children),
             .block(.epigraph, _, let children), .block(.poem, _, let children),
             .block(.list, _, let children), .block(.figure, _, let children):
            for child in children { collect(child, into: &paragraphs, label: label) }
        case .block(_, let attrs, let children):
            // Линия на весь абзац — из оформления книги (`text-decoration` у `p`).
            var lines = Lines()
            lines.underline = attrs.style.underline
            lines.strikethrough = attrs.style.strikethrough
            let paragraph = inline(children, intent: [], lines: lines)
            if !String(paragraph.characters).trimmed.isEmpty { paragraphs.append(trimLeading(paragraph)) }
        case .text, .inline:
            let paragraph = inline([node], intent: [], lines: Lines())
            if !String(paragraph.characters).trimmed.isEmpty { paragraphs.append(trimLeading(paragraph)) }
        case .image, .rule:
            break
        case .math(let formula):
            // В поповере сноски — текст формулы (TeX или линейная запись).
            let paragraph = AttributedString(formula.text)
            if !String(paragraph.characters).trimmed.isEmpty { paragraphs.append(paragraph) }
        }
    }

    /// Подчёркивание и зачёркивание: у SwiftUI это атрибуты текста, а не намерение
    /// оформления, — `Text` иначе их не рисует.
    struct Lines {
        var underline = false
        var strikethrough = false
    }

    private static func inline(_ nodes: [DocumentNode], intent: InlinePresentationIntent, lines: Lines) -> AttributedString {
        var result = AttributedString()
        for node in nodes {
            switch node {
            case .text(let raw):
                var piece = AttributedString(TextNormalizer.normalize(raw).replacingOccurrences(of: "\u{2028}", with: "\n"))
                if !intent.isEmpty { piece.inlinePresentationIntent = intent }
                if lines.underline { piece.underlineStyle = .single }
                if lines.strikethrough { piece.strikethroughStyle = .single }
                result += piece
            case .inline(let kind, let children):
                var nested = intent
                var nestedLines = lines
                switch kind {
                case .emphasis: nested.insert(.emphasized)
                case .strong: nested.insert(.stronglyEmphasized)
                case .code: nested.insert(.code)
                case .strikethrough: nestedLines.strikethrough = true
                case .underline: nestedLines.underline = true
                default: break
                }
                result += inline(children, intent: nested, lines: nestedLines)
            case .block(_, _, let children):
                result += inline(children, intent: intent, lines: lines)
            case .math(let formula):
                result += AttributedString(formula.text)
            case .image, .rule:
                break
            }
        }
        return result
    }

    private static func trimLeading(_ text: AttributedString) -> AttributedString {
        var text = text
        while let first = text.characters.first, first.isWhitespace {
            text.removeSubrange(text.startIndex..<text.index(afterCharacter: text.startIndex))
        }
        return text
    }
}
#endif
