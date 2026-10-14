import CoreText
import MBookReader
import MBookTypeset
import SwiftUI

/// Отрывок в варианте вёрстки — тем же CoreText, что и страница книги: гарнитура,
/// кегль, интерлиньяж, поля, выключка и мягкие переносы как в читалке (ADR-106).
/// Ширина колонки — ширина вью минус поля варианта: на iPhone и iPad калибровка
/// открывается на весь экран, и строка той же длины, что в книге.
struct CalibrationPassageView: View {
    let text: String
    let language: String
    let set: TypographySet
    let settings: ReaderSettings
    let theme: ReaderTheme

    var body: some View {
        GeometryReader { proxy in
            let column = max(proxy.size.width - 2 * set.horizontalMargin, 120)
            let typeset = Typeset(text: text, language: language, set: set, settings: settings, theme: theme, width: column)
            ScrollView {
                Canvas { context, size in
                    context.withCGContext { cg in typeset.draw(in: cg, height: size.height) }
                }
                .frame(width: column, height: typeset.height)
                .padding(.horizontal, set.horizontalMargin)
                .padding(.vertical, 24)
                .accessibilityElement()
                .accessibilityLabel(text)
            }
        }
        .background(Color(cgColor: theme.background))
    }

    /// Свёрстанный отрывок: высота известна до отрисовки — под неё и вью.
    struct Typeset {
        let framesetter: CTFramesetter
        let width: CGFloat
        let height: CGFloat

        init(text: String, language: String, set: TypographySet, settings: ReaderSettings, theme: ReaderTheme, width: CGFloat) {
            let attributed = Self.attributed(text, language: language, set: set, settings: settings, theme: theme)
            framesetter = CTFramesetterCreateWithAttributedString(attributed)
            self.width = width
            let size = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter, CFRange(location: 0, length: 0), nil, CGSize(width: width, height: .greatestFiniteMagnitude), nil
            )
            height = ceil(size.height) + 2
        }

        func draw(in context: CGContext, height: CGFloat) {
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
            context.saveGState()
            // CoreText рисует снизу вверх.
            context.textMatrix = .identity
            context.translateBy(x: 0, y: height)
            context.scaleBy(x: 1, y: -1)
            CTFrameDraw(frame, context)
            context.restoreGState()
        }

        static func attributed(_ text: String, language: String, set: TypographySet, settings: ReaderSettings, theme: ReaderTheme) -> NSAttributedString {
            let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: set.fontFamily] as CFDictionary)
            let font = CTFontCreateWithFontDescriptor(descriptor, set.fontSize, nil)
            let justified = settings.justified
            let body = justified && settings.hyphenation ? hyphenated(text, language: language) : text

            var alignment: CTTextAlignment = justified ? .justified : .left
            var lineHeight = CGFloat(set.lineHeightMultiple)
            var indent = CGFloat(set.fontSize * 1.5)
            var spacing = CGFloat(set.fontSize * 0.2)
            let style = withUnsafeMutablePointer(to: &alignment) { alignmentPointer in
                withUnsafeMutablePointer(to: &lineHeight) { heightPointer in
                    withUnsafeMutablePointer(to: &indent) { indentPointer in
                        withUnsafeMutablePointer(to: &spacing) { spacingPointer in
                            let settings = [
                                CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignmentPointer),
                                CTParagraphStyleSetting(spec: .lineHeightMultiple, valueSize: MemoryLayout<CGFloat>.size, value: heightPointer),
                                CTParagraphStyleSetting(spec: .firstLineHeadIndent, valueSize: MemoryLayout<CGFloat>.size, value: indentPointer),
                                CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: MemoryLayout<CGFloat>.size, value: spacingPointer),
                            ]
                            return CTParagraphStyleCreate(settings, settings.count)
                        }
                    }
                }
            }
            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): theme.foreground,
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style,
                NSAttributedString.Key(kCTLanguageAttributeName as String): language,
            ]
            return NSAttributedString(string: body, attributes: attributes)
        }

        /// Мягкие переносы по системному словарю — как в книге: CoreText рвёт по ним
        /// строку и ставит дефис.
        static func hyphenated(_ text: String, language: String) -> String {
            var result = ""
            var word = ""
            func flush() {
                if word.count >= 6 {
                    let points = Set(WordHyphenation.points(in: word, language: language))
                    var offset = 0
                    for character in word {
                        if points.contains(offset) { result.append("\u{00AD}") }
                        result.append(character)
                        offset += character.utf16.count
                    }
                } else {
                    result += word
                }
                word = ""
            }
            for character in text {
                if character.isLetter { word.append(character) } else {
                    flush()
                    result.append(character)
                }
            }
            flush()
            return result
        }
    }
}
