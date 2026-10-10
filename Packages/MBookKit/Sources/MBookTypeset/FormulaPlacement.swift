import CoreGraphics
import CoreText
import Foundation

/// Формула в строке главы (ADR-073). Значение `formulaAttributeName` на всех знаках
/// формулы — по нему вёрстка находит её целиком (выделение, подсветка, слово под пальцем).
///
/// Как формула лежит в строке: `U+FFFC` с run delegate во всю ширину, подъём и спуск
/// формулы, а за ним текст формулы (TeX, подпись или линейная запись) — каждый знак
/// после `U+2060` WORD JOINER и с run delegate нулевой ширины. Соединитель запрещает
/// разрыв строки внутри формулы, нулевая ширина прячет текст, а для поиска,
/// копирования, чтения вслух и места чтения текст остаётся текстом: заполнитель и
/// соединители — скрытые знаки, как мягкий перенос (`TypesetChapter.plainOffset`).
public final class FormulaPlacement: @unchecked Sendable {
    public let box: MathBox
    /// Ужатие: широкая формула сжимается до ширины колонки.
    public let scale: CGFloat
    public let display: Bool

    init(box: MathBox, scale: CGFloat, display: Bool) {
        self.box = box
        self.scale = scale
        self.display = display
    }

    public var width: CGFloat { box.width * scale }
    public var ascent: CGFloat { box.ascent * scale }
    public var descent: CGFloat { box.descent * scale }

    /// Делегат заполнителя: CoreText резервирует под формулу ровно её место.
    func makeDelegate() -> CTRunDelegate? {
        let callbacks = CTRunDelegateCallbacks(
            version: kCTRunDelegateCurrentVersion,
            dealloc: { pointer in pointer.deallocate() },
            getAscent: { pointer in pointer.assumingMemoryBound(to: CGFloat.self)[1] },
            getDescent: { pointer in pointer.assumingMemoryBound(to: CGFloat.self)[2] },
            getWidth: { pointer in pointer.assumingMemoryBound(to: CGFloat.self)[0] }
        )
        let storage = UnsafeMutablePointer<CGFloat>.allocate(capacity: 3)
        storage[0] = width
        storage[1] = ascent
        storage[2] = descent
        guard let delegate = withUnsafePointer(to: callbacks, { CTRunDelegateCreate($0, storage) }) else {
            storage.deallocate()
            return nil
        }
        return delegate
    }

    /// Делегат текста формулы: ни ширины, ни высоты.
    nonisolated(unsafe) static let hiddenDelegate: CTRunDelegate? = {
        let callbacks = CTRunDelegateCallbacks(
            version: kCTRunDelegateCurrentVersion,
            dealloc: { _ in },
            getAscent: { _ in 0 },
            getDescent: { _ in 0 },
            getWidth: { _ in 0 }
        )
        return withUnsafePointer(to: callbacks) { CTRunDelegateCreate($0, nil) }
    }()

    /// Заполнитель и соединитель — знаки вёрстки, не текста.
    static let placeholder: unichar = 0xFFFC
    static let joiner: unichar = 0x2060
}

/// Формула: значение — `FormulaPlacement`, на заполнителе и на тексте формулы.
public let formulaAttributeName = NSAttributedString.Key("MBookFormula")
/// Только на заполнителе: здесь формулу рисовать.
public let formulaHeadAttributeName = NSAttributedString.Key("MBookFormulaHead")
