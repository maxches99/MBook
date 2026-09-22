#if canImport(UIKit)
import CoreGraphics
import MBookTypeset
import UIKit

/// Одна страница книги. Ничего не хранит между отрисовками: страница — диапазон,
/// картинка выводится из него заново (ARCHITECTURE §4.3).
final class PageView: UIView {
    struct Content {
        let chapter: TypesetChapter
        let page: PageBox
        let images: [String: CGImage]
        let theme: ReaderTheme
        let insets: UIEdgeInsets
        let highlight: NSRange?
    }

    private let renderer = PageRenderer()

    var content: Content? {
        didSet {
            backgroundColor = UIColor(cgColor: content?.theme.background ?? UIColor.systemBackground.cgColor)
            updateAccessibility()
            setNeedsDisplay()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    var columnSize: CGSize {
        guard let insets = content?.insets else { return bounds.size }
        return CGSize(
            width: bounds.width - insets.left - insets.right,
            height: bounds.height - insets.top - insets.bottom
        )
    }

    override func draw(_ rect: CGRect) {
        guard let content, let context = UIGraphicsGetCurrentContext() else { return }
        context.setFillColor(content.theme.background)
        context.fill(bounds)

        let insets = content.insets
        let column = CGSize(
            width: bounds.width - insets.left - insets.right,
            height: bounds.height - insets.top - insets.bottom
        )
        guard column.width > 1, column.height > 1 else { return }

        // CoreText рисует в системе координат с осью Y вверх.
        context.textMatrix = .identity
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.translateBy(x: insets.left, y: insets.bottom)

        renderer.draw(
            page: content.page,
            chapter: content.chapter,
            in: context,
            columnSize: column,
            theme: content.theme,
            images: content.images,
            highlight: content.highlight
        )
    }

    /// VoiceOver читает страницу как один элемент: текста диапазона достаточно,
    /// движок синтеза для этого не нужен (ARCHITECTURE §10).
    private func updateAccessibility() {
        guard let content else {
            accessibilityLabel = nil
            return
        }
        var text = (content.chapter.attributed.string as NSString)
            .substring(with: content.page.range)
            .replacingOccurrences(of: "\u{00AD}", with: "")

        // Картинка в тексте — один символ-заполнитель: подменяем его подписью,
        // иначе VoiceOver прочитает страницу с пропуском.
        content.chapter.attributed.enumerateAttribute(
            imageAltAttributeName, in: content.page.range
        ) { value, _, _ in
            guard let alt = value as? String else { return }
            text = text.replacingOccurrences(of: "\u{FFFC}", with: alt, options: [], range: nil)
        }
        accessibilityLabel = text.replacingOccurrences(of: "\u{FFFC}", with: " ")
    }
}
#endif
