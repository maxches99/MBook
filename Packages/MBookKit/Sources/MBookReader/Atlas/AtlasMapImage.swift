import CoreGraphics
import Foundation
import MBookDomain

/// Рисунок-карта в книге: у фэнтези карта мира обычно стоит в начале книги, с
/// подписью «Карта» или под заголовком «Map of Middle-earth».
public enum AtlasMapImage {
    public struct Candidate: Sendable, Hashable, Identifiable {
        public let resource: String
        public let spine: Int
        public let caption: String?
        /// 3 — «карта» в подписи или alt; 2 — в заголовке главы или перед рисунком;
        /// 1 — широкий крупный рисунок в первых главах (не обложка).
        public let score: Int
        public var id: String { resource }
    }

    /// Формы слова «карта» на языках книг; «картина» и «карточка» — не карта.
    static let keywords: Set<String> = [
        "карта", "карты", "карте", "карту", "картой", "карти", "мапа", "map", "maps", "karte", "carte", "cartes",
        "mapa", "mapas", "mappa", "kaart", "mapy", "地图", "地図",
    ]

    static func mentionsMap(_ text: String?) -> Bool {
        guard let text else { return false }
        let words = text.lowercased().components(separatedBy: CharacterSet.letters.inverted)
        return words.contains { keywords.contains($0) } || keywords.contains { $0.count <= 2 && text.contains($0) }
    }

    /// Кандидаты по убыванию уверенности. `frontMatter` — сколько первых глав считать
    /// «началом книги».
    public static func find(in chapters: [(spine: Int, title: String, node: DocumentNode)], frontMatter: Int = 4) -> [Candidate] {
        var result: [Candidate] = []
        var seen = Set<String>()
        for chapter in chapters {
            var heading: String?
            var imagesInChapter = 0
            func visit(_ node: DocumentNode, figureCaption: String?) {
                switch node {
                case .image(let ref, let alt, let size):
                    imagesInChapter += 1
                    guard !seen.contains(ref.identifier) else { return }
                    var score = 0
                    if mentionsMap(alt) || mentionsMap(figureCaption) {
                        score = 3
                    } else if mentionsMap(chapter.title) || mentionsMap(heading) {
                        score = 2
                    } else if chapter.spine < frontMatter, let size, size.width >= 600, size.width >= size.height * 1.05,
                              !(chapter.spine == 0 && imagesInChapter == 1) {
                        score = 1
                    }
                    guard score > 0 else { return }
                    seen.insert(ref.identifier)
                    let caption = [figureCaption, alt].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty }
                    result.append(Candidate(resource: ref.identifier, spine: chapter.spine, caption: caption, score: score))
                case .block(.heading, _, let children):
                    heading = DocumentNode.block(.paragraph, attrs: .none, children: children).plainText
                    children.forEach { visit($0, figureCaption: figureCaption) }
                case .block(.figure, _, let children):
                    // Подпись — текст фигуры без alt картинок.
                    let caption = children.filter { if case .image = $0 { false } else { true } }.map(\.plainText).joined()
                    children.forEach { visit($0, figureCaption: caption.isEmpty ? figureCaption : caption) }
                case .block(_, _, let children), .inline(_, let children):
                    children.forEach { visit($0, figureCaption: figureCaption) }
                case .text, .rule, .math:
                    break
                }
            }
            visit(chapter.node, figureCaption: nil)
        }
        // Порядок в книге — при равной уверенности (сортировка не устойчивая).
        return result.enumerated().sorted { ($0.element.score, -$0.offset) > ($1.element.score, -$1.offset) }.map(\.element)
    }
}
