import CoreText
import Foundation
import Testing
@testable import MBookTypeset

@Suite("Знак ударения над гласной")
struct StressMarksTests {
    private let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
    private let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)

    private func lineWidth(_ text: NSAttributedString) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(text), nil, nil, nil))
    }

    @Test("Шрифт со знаком-«пробелом» (Georgia): ширина слова та же, что без ударения")
    func spacingMarkDoesNotWiden() {
        let font = CTFontCreateWithName("Georgia" as CFString, 20, nil)
        let plain = NSAttributedString(string: "Тому", attributes: [fontKey: font])
        let stressed = NSMutableAttributedString(string: "То\u{0301}му", attributes: [fontKey: font])
        #expect(lineWidth(stressed) > lineWidth(plain) + 5)  // до правки: знак расталкивал буквы

        StressMarks.fix(stressed, range: NSRange(location: 0, length: stressed.length))
        #expect(abs(lineWidth(stressed) - lineWidth(plain)) < 0.5)
    }

    @Test("Шрифт, где знак комбинирующий, не трогаем")
    func combiningMarkUntouched() {
        let font = CTFontCreateWithName("Charter" as CFString, 20, nil)
        let stressed = NSMutableAttributedString(string: "То\u{0301}му", attributes: [fontKey: font])
        StressMarks.fix(stressed, range: NSRange(location: 0, length: stressed.length))
        var found = false
        stressed.enumerateAttribute(kernKey, in: NSRange(location: 0, length: stressed.length)) { value, _, _ in
            if value != nil { found = true }
        }
        #expect(!found)
    }
}
